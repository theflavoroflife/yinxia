// 同步（design.md §6.7）的 Dart 侧：SyncRepository 对着真核心，SyncEngine 用一个
// 「拿另一个真核心当服务器」的假 SyncServer（echo 模式）跑端到端——A 推、hub
// 转发、B 拉，和 yinxiad 的行为一致，只是少了 HTTP 那一层（那层在
// sync_server_test 里单独测）。
import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:yinxia/config/app_config.dart';
import 'package:yinxia/core/models/sync.dart';
import 'package:yinxia/core/ffi/core_client.dart';
import 'package:yinxia/features/sync/data/sync_repository.dart';
import 'package:yinxia/features/sync/data/sync_server.dart';
import 'package:yinxia/features/library/data/library_repository.dart';
import 'package:yinxia/features/playback/data/playback_repository.dart';
import 'package:yinxia/features/sync/sync_engine.dart';

import '../../core_test_util.dart';

typedef ChangeBatch = List<Map<String, dynamic>>;

/// 拿一个真核心当服务器：pull = 读它的 change_log，push = 以 echo 模式合进
/// 它的库（赢了的变更进它的 change_log，别的客户端才拉得到）。
class FakeHub implements SyncServer {
  FakeHub(this.repo, this.core, {this.acceptsCode = '123456'});
  final SyncRepository repo;
  final CoreClient core; // L2 的 listTracks 直接查 hub 的库

  final String acceptsCode;
  final pushed = <ChangeBatch>[];
  bool up = false;
  int healthChecks = 0;
  Future<void>? healthGate;
  Future<SyncChanges> Function()? pullOverride;
  Future<SyncApplyReport> Function(ChangeBatch)? pushOverride;

  @override
  Future<void> checkHealth() async {
    healthChecks++;
    await healthGate;
    if (!up) throw const SyncServerException('连不上服务器：refused');
  }

  @override
  Future<PairingResult> pair(String code, String deviceName) async {
    if (code != acceptsCode) {
      throw const SyncServerException('配对码不对或已过期', code: 403);
    }
    return PairingResult(token: 'tok-${deviceName.hashCode.abs()}');
  }

  @override
  Future<SyncChanges> pull(int cursor,
          {int limit = SyncApplyReport.kPullLimit, String? excludeDevice}) =>
      pullOverride?.call() ??
      repo.changes(
          afterSeq: cursor, limit: limit, excludeDevice: excludeDevice);

  @override
  Future<SyncApplyReport> push(List<Map<String, dynamic>> changes) {
    pushed.add(changes);
    return pushOverride?.call(changes) ?? repo.apply(changes, echo: true);
  }

  /// L2：曲库就是 hub 那个真核心的库；文件地址是假的（L2 用例只看入队）。
  @override
  Future<({int total, List<Map<String, dynamic>> items})> listTracks(
      {int offset = 0, int limit = 200}) async {
    final page = await core
        .call('library.tracks.query', {'offset': offset, 'limit': limit});
    return (
      total: page['total'] as int? ?? 0,
      items: <Map<String, dynamic>>[
        for (final e in (page['items'] as List? ?? const []))
          if (e is Map<String, dynamic>) e,
      ],
    );
  }

  @override
  String trackStreamUrl(String serverTrackId) =>
      'http://hub/api/v1/tracks/$serverTrackId/stream';

  @override
  Map<String, String> get authHeaders => const {'Authorization': 'Bearer hub'};
}

void main() {
  group('sync repository',
      skip: coreLibraryAvailable ? null : kNoCoreLibraryReason, () {
    test('status 的缺省值；playlist.create 进本机流水；apply 落外部歌单', () async {
      final f = await CoreFixture.open();
      final repo = SyncRepository(f.core);
      final s0 = await repo.status();
      expect(s0.deviceId, isNotEmpty);
      expect(s0.latestSeq, 0);
      expect(s0.pushCursor, 0);
      expect(s0.pullCursor, 0);
      expect(s0.pending, 0);

      await f.core.call('playlist.create', {'name': '本地'});
      final changes = await repo.changes();
      expect(changes.changes, hasLength(1));
      expect(changes.changes.first['entity'], 'playlists');
      expect(changes.changes.first['payload']['name'], '本地');
      expect(changes.nextSeq, 1);

      final foreign = <String, dynamic>{
        'entity': 'playlists',
        'entityId': 'p-from-phone',
        'op': 'upsert',
        'rev': 0,
        'updatedAt': 1000,
        'deviceId': 'dev-phone',
        'payload': {
          'id': 'p-from-phone',
          'name': '来自手机',
          'sortKey': 'A0',
          'createdAt': 1000
        },
      };
      final rep = await repo.apply([foreign], cursor: 7);
      expect(rep.applied, 1);
      expect((await repo.status()).pullCursor, 7);
      // 客户端模式不回声：本机流水仍只有自己那一条。
      expect((await repo.status()).latestSeq, 1);
      final lists = await f.core.call('playlist.list');
      expect((lists['items'] as List).map((e) => e['name']),
          containsAll(['本地', '来自手机']));

      // 同一条再 apply：duplicate；坏变更只记 failed。
      final again = await repo.apply([foreign]);
      expect(again.duplicate, 1);
      final bad = Map<String, dynamic>.from(foreign)
        ..['entity'] = 'playlist_items';
      final mixed = await repo.apply([bad, foreign]);
      expect(mixed.failed, 1);
      expect(mixed.results.first['status'], 'failed');

      await repo.markPushed(1);
      expect((await repo.changes()).changes, isEmpty);
      await repo.reset();
      final s1 = await repo.status();
      expect(s1.pushCursor, 0);
      expect(s1.pullCursor, 0);
    });
  });

  group('sync engine', skip: coreLibraryAvailable ? null : kNoCoreLibraryReason,
      () {
    late CoreFixture a, hub, b;
    setUp(() async {
      a = await CoreFixture.open();
      hub = await CoreFixture.open();
      b = await CoreFixture.open();
    });

    Future<SyncEngine> engine(CoreFixture client, SyncServer server) async =>
        SyncEngine(SyncRepository(client.core), server, AppConfig.forTesting());

    Future<List<String>> playlistNames(CoreFixture f) async {
      final lists = await f.core.call('playlist.list');
      return [
        for (final e in (lists['items'] as List)) (e as Map)['name'] as String,
      ];
    }

    test('A 建歌单 → 推到 hub → B 拉到；再同步是空操作', () async {
      final fake = FakeHub(SyncRepository(hub.core), hub.core)..up = true;
      await a.core.call('playlist.create', {'name': 'Road'});
      await b.core.call('playlist.create', {'name': 'B 自己的'});

      final r1 = await (await engine(a, fake)).syncOnce();
      expect(r1.pushed, 1);
      expect(r1.pulled, 0);
      expect(fake.pushed, hasLength(1));
      expect(await playlistNames(hub), contains('Road'));

      final r2 = await (await engine(b, fake)).syncOnce();
      expect(r2.pulled, 1);
      expect(r2.applied, 1);
      expect(r2.pushed, 1); // B 自己的歌单也推上去了
      expect(await playlistNames(b), containsAll(['Road', 'B 自己的']));
      expect(await playlistNames(hub), containsAll(['Road', 'B 自己的']));

      // A 再同步：把 B 的歌单拉下来，然后没有东西可推。
      final r3 = await (await engine(a, fake)).syncOnce();
      expect(r3.pulled, 1);
      expect(r3.pushed, 0);
      expect(await playlistNames(a), containsAll(['Road', 'B 自己的']));

      final r4 = await (await engine(a, fake)).syncOnce();
      expect(r4.pulled, 0);
      expect(r4.pushed, 0);
      expect(r4.summary(), contains('已是最新'));
      // 自己推上去的不会被还回来（excludeDevice）；空页把游标直接推到服务器的
      // 最大 seq，下次不用再扫这一段。
      expect(fake.pushed, hasLength(2));
      final aStatus = await SyncRepository(a.core).status();
      final hubStatus = await SyncRepository(hub.core).status();
      expect(aStatus.pullCursor, hubStatus.latestSeq);
    });

    test('B 改名 → 推 → A 拉到新名字', () async {
      final fake = FakeHub(SyncRepository(hub.core), hub.core)..up = true;
      await a.core.call('playlist.create', {'name': 'Road'});
      await (await engine(a, fake)).syncOnce();
      await (await engine(b, fake)).syncOnce();
      final hubLists = await hub.core.call('playlist.list');
      final id = ((hubLists['items'] as List).first as Map)['id'] as String;
      await b.core.call('playlist.rename', {'id': id, 'name': 'Road trip'});
      await (await engine(b, fake)).syncOnce();
      await (await engine(a, fake)).syncOnce();
      expect(await playlistNames(a), ['Road trip']);
      expect(await playlistNames(hub), ['Road trip']);
    });

    test('连不上服务器就抛，游标原地不动', () async {
      final fake = FakeHub(SyncRepository(hub.core), hub.core)..up = false;
      await a.core.call('playlist.create', {'name': 'Road'});
      await expectLater((await engine(a, fake)).syncOnce(),
          throwsA(isA<SyncServerException>()));
      expect((await SyncRepository(a.core).status()).pushCursor, 0);
    });

    test('手动和定时的同步请求合并为同一轮', () async {
      final gate = Completer<void>();
      final fake = FakeHub(SyncRepository(hub.core), hub.core)
        ..up = true
        ..healthGate = gate.future;
      await a.core.call('playlist.create', {'name': 'Road'});
      final sync = await engine(a, fake);
      final first = sync.syncOnce();
      final second = sync.syncOnce();
      expect(first, same(second));
      gate.complete();
      expect((await second).pushed, 1);
      expect(fake.healthChecks, 1);
      expect(fake.pushed, hasLength(1));
    });

    test('推送只确认一部分时保留游标，重推不重复入库', () async {
      final hubRepo = SyncRepository(hub.core);
      final fake = FakeHub(hubRepo, hub.core)..up = true;
      final repo = SyncRepository(a.core);
      final config = AppConfig.forTesting();
      final sync = SyncEngine(repo, fake, config);
      await a.core.call('playlist.create', {'name': 'Front'});
      await a.core.call('playlist.create', {'name': 'Back'});
      fake.pushOverride = (batch) async {
        await hubRepo.apply([batch.first], echo: true);
        return const SyncApplyReport(
          applied: 1,
          stale: 0,
          duplicate: 0,
          unresolved: 0,
          failed: 1,
        );
      };

      await expectLater(sync.syncOnce(), throwsA(isA<SyncServerException>()));
      expect((await repo.status()).pushCursor, 0);
      expect(config.syncLastSyncAt, 0);
      expect(await playlistNames(hub), ['Front']);

      fake.pushOverride = null;
      expect((await sync.syncOnce()).pushed, 2);
      expect((await repo.status()).pushCursor, 2);
      expect(await playlistNames(hub), unorderedEquals(['Front', 'Back']));
    });

    test('拉取序号和下一页游标不一致时，不推进游标', () async {
      final fake = FakeHub(SyncRepository(hub.core), hub.core)..up = true;
      final repo = SyncRepository(a.core);
      fake.pullOverride = () async => const SyncChanges(
            changes: [
              {'seq': 1}
            ],
            nextSeq: 0,
            latestSeq: 2,
          );

      await expectLater((await engine(a, fake)).syncOnce(),
          throwsA(isA<SyncServerException>()));
      expect((await repo.status()).pullCursor, 0);
    });

    test('整页合并失败时回滚曲库和游标，修复后重新拉取', () async {
      final hubRepo = SyncRepository(hub.core);
      final fake = FakeHub(hubRepo, hub.core)..up = true;
      await hub.core.call('playlist.create', {'name': 'Remote'});
      final page = await hubRepo.changes();
      fake.pullOverride = () async => SyncChanges(
            changes: [
              ...page.changes,
              {...page.changes.single, 'seq': 2, 'entity': 'unsupported'},
            ],
            nextSeq: 2,
            latestSeq: 2,
          );
      final sync = await engine(a, fake);
      await expectLater(sync.syncOnce(), throwsA(isA<SyncServerException>()));
      expect((await SyncRepository(a.core).status()).pullCursor, 0);
      expect(await playlistNames(a), isEmpty);

      fake.pullOverride = null;
      expect((await sync.syncOnce()).applied, 1);
      expect(await playlistNames(a), ['Remote']);
    });

    test('解除配对后晚到的拉取响应不能回写旧游标', () async {
      final hubRepo = SyncRepository(hub.core);
      final fake = FakeHub(hubRepo, hub.core)..up = true;
      await hub.core.call('playlist.create', {'name': 'Already Seen'});
      await hub.core.call('playlist.create', {'name': 'Remote'});
      final page = await hubRepo.changes(afterSeq: 1);
      final response = Completer<SyncChanges>();
      final requested = Completer<void>();
      fake.pullOverride = () {
        requested.complete();
        return response.future;
      };
      final repo = SyncRepository(a.core);
      await repo.apply(const [], cursor: 1);
      final config = AppConfig.forTesting()..syncToken = 'old-token';
      final sync = SyncEngine(repo, fake, config);
      final run = expectLater(sync.syncOnce(), throwsA(isA<SyncCancelled>()));
      await requested.future;
      await sync.unpair();
      response.complete(page);
      await run;
      expect((await repo.status()).pullCursor, 0);
      expect(config.syncToken, isEmpty);
      expect(config.syncLastSyncAt, 0);
      expect(await playlistNames(a), isEmpty);
      await expectLater(sync.syncOnce(), throwsA(isA<SyncCancelled>()));
    });

    test('播放历史 / 进度也同步：A 播过 → B 的最近播放里有、进度对得上', () async {
      // 两边各扫进同一首（没打标签的 WAV，按标题 + 时长的指纹对上）。
      Future<String> scanSong(CoreFixture f) async {
        final sep = Platform.pathSeparator;
        final music = f.sub('music');
        writeWav('$music${sep}Ann${sep}One${sep}01.wav');
        final library = LibraryRepository(f.core);
        await library.addRoot(music);
        await library.startScan();
        await waitForScan(f.core);
        return (await library.queryTracks()).items.single.id;
      }

      final idA = await scanSong(a);
      final idB = await scanSong(b);
      final fake = FakeHub(SyncRepository(hub.core), hub.core)..up = true;
      final playbackA = PlaybackRepository(a.core);

      await playbackA.recordPlay(idA, playedAt: 5000, positionMs: 1200);
      await playbackA.setPlayState(idA, 9000);
      final hubStatusBefore = await SyncRepository(hub.core).status();
      expect(hubStatusBefore.latestSeq, 0);
      await (await engine(a, fake)).syncOnce();
      await (await engine(b, fake)).syncOnce();

      final historyB = await PlaybackRepository(b.core).history();
      expect(historyB, hasLength(1));
      expect(historyB.single.trackId, idB); // 落在 B 自己的曲目上
      expect(historyB.single.playedAt, 5000);
      final stateB = await b.core.call('playstate.get', {'trackId': idB});
      expect(stateB['positionMs'], 9000);

      // 再同步一轮不重复。
      await (await engine(a, fake)).syncOnce();
      await (await engine(b, fake)).syncOnce();
      expect(await PlaybackRepository(b.core).history(), hasLength(1));
    });

    test('配对换 token；解除配对清游标但留着歌单', () async {
      final fake = FakeHub(SyncRepository(hub.core), hub.core)..up = true;
      final e = await engine(a, fake);
      await expectLater(e.pair('000000'), throwsA(isA<SyncServerException>()));
      await e.pair('123456');
      final config = AppConfig.forTesting();
      final e2 = SyncEngine(SyncRepository(a.core), fake, config);
      await e2.pair('123456');
      expect(config.syncToken, isNotEmpty);
      await a.core.call('playlist.create', {'name': 'Road'});
      await e2.syncOnce();
      expect((await SyncRepository(a.core).status()).pushCursor, 1);
      await e2.unpair();
      expect(config.syncToken, isEmpty);
      expect((await SyncRepository(a.core).status()).pushCursor, 0);
      expect(await playlistNames(a), ['Road']);
    });
  });
}
