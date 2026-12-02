// L2 文件同步（features/sync/l2_sync.dart，requirements §8.4）：两个真核心——hub
// 有曲库，A 只有 L1 同步过来的歌单占位项——跑一轮 plan()：A 该入队一条 l2 下载
// （地址、扩展名、鉴权头），再跑是「已在队列」，本机有了是「已有」，计费网络
// 下推迟。匹配规则（hintFromTrackRef / matchHint）单独验。
import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:yinxia/config/app_config.dart';
import 'package:yinxia/core/ffi/core_client.dart';
import 'package:yinxia/core/models/sync.dart';
import 'package:yinxia/features/downloads/data/download_repository.dart';
import 'package:yinxia/features/library/data/library_repository.dart';
import 'package:yinxia/features/playlist/data/playlist_repository.dart';
import 'package:yinxia/features/sync/data/sync_repository.dart';
import 'package:yinxia/features/sync/data/sync_server.dart';
import 'package:yinxia/features/sync/l2_sync.dart';
import 'package:yinxia/features/sync/sync_engine.dart';

import '../../core_test_util.dart';

/// hub = 另一个真核心：曲库查它的库，L1 走 echo 模式。
class _Hub implements SyncServer {
  _Hub(this.core);
  final CoreClient core;
  late SyncRepository repo = SyncRepository(core);
  bool up = true;
  Future<void> Function()? beforeListTracks;

  @override
  Future<void> checkHealth() async {
    if (!up) throw const SyncServerException('down');
  }

  @override
  Future<PairingResult> pair(String code, String deviceName) async =>
      const PairingResult(token: 'tok');

  @override
  Future<SyncChanges> pull(int cursor,
          {int limit = SyncApplyReport.kPullLimit, String? excludeDevice}) =>
      repo.changes(
          afterSeq: cursor, limit: limit, excludeDevice: excludeDevice);

  @override
  Future<SyncApplyReport> push(List<Map<String, dynamic>> changes) =>
      repo.apply(changes, echo: true);

  @override
  Future<({int total, List<Map<String, dynamic>> items})> listTracks(
      {int offset = 0, int limit = 200}) async {
    final before = beforeListTracks;
    if (before != null) await before();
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
      'http://hub:8720/api/v1/tracks/$serverTrackId/stream';

  @override
  Map<String, String> get authHeaders => const {'Authorization': 'Bearer tok'};
}

void main() {
  group('L2 plan', skip: coreLibraryAvailable ? null : kNoCoreLibraryReason,
      () {
    late CoreFixture a, hub;
    late AppConfig config;
    late _Hub server;

    setUp(() async {
      a = await CoreFixture.open();
      hub = await CoreFixture.open();
      server = _Hub(hub.core);
      config = AppConfig.forTesting();
    });

    /// hub 扫进一首没标签的 WAV（标题来自文件名「01」，时长 500ms）。
    Future<void> scanHub() async {
      final sep = Platform.pathSeparator;
      writeWav(hub.sub('music${sep}Ann${sep}One${sep}01.wav'));
      final library = LibraryRepository(hub.core);
      await library.addRoot(hub.sub('music'));
      await library.startScan();
      await waitForScan(hub.core);
    }

    /// A 配对后先做一轮 L1：hub 上的歌单（含那一首）同步成 A 上的占位项。
    Future<L2Sync> l1Synced() async {
      final hubPlaylists = PlaylistRepository(hub.core);
      final playlist = await hubPlaylists.create('Road');
      final trackId =
          (await LibraryRepository(hub.core).queryTracks()).items.single.id;
      await hubPlaylists.addItems(playlist, [trackId]);
      config.syncToken = 'tok';
      await SyncEngine(SyncRepository(a.core), server, config).syncOnce();
      config.syncCarryPlaylists = [playlist];
      return L2Sync(server, DownloadRepository(a.core),
          LibraryRepository(a.core), PlaylistRepository(a.core), config);
    }

    test('解除配对时旧曲库响应不能继续入队', () async {
      await scanHub();
      final planner = await l1Synced();
      final requested = Completer<void>();
      final allowReply = Completer<void>();
      server.beforeListTracks = () {
        requested.complete();
        return allowReply.future;
      };
      final run = planner.plan();
      await requested.future;
      config.syncToken = '';
      allowReply.complete();
      expect((await run).queued, 0);
      expect(await DownloadRepository(a.core).list(), isEmpty);
    });

    test('歌单里的占位项 → 对照服务器曲库 → 入队一条带鉴权头的 l2 下载', () async {
      await scanHub();
      final l2 = await l1Synced();
      final serverTrack =
          (await LibraryRepository(hub.core).queryTracks()).items.single;
      // 前提：A 上只有占位项，没有曲目。
      expect((await LibraryRepository(a.core).queryTracks()).items, isEmpty);

      final report = await l2.plan();
      expect(report.wanted, 1);
      expect(report.queued, 1);
      expect(report.alreadyLocal, 0);
      expect(report.notOnServer, 0);
      expect(report.summary(), contains('新拉取 1 首'));

      final downloads = await DownloadRepository(a.core).list();
      expect(downloads, hasLength(1));
      final task = downloads.single;
      expect(task.kind, 'l2');
      expect(task.sourceId, kL2SourceId);
      expect(task.remoteId, serverTrack.id);
      expect(
          task.url, 'http://hub:8720/api/v1/tracks/${serverTrack.id}/stream');
      expect(task.format, 'wav');
      expect(task.title, '01');

      // 再规划：已在队列，不再入队。
      final again = await l2.plan();
      expect(again.queued, 0);
      expect(again.alreadyQueued, 1);
      expect(await DownloadRepository(a.core).list(), hasLength(1));
    });

    test('本机已经有这首歌 → 算已有，不入队', () async {
      await scanHub();
      final l2 = await l1Synced();
      // A 也把同一个文件扫进来（指纹对得上）。
      final sep = Platform.pathSeparator;
      writeWav(a.sub('music${sep}Ann${sep}One${sep}01.wav'));
      final library = LibraryRepository(a.core);
      await library.addRoot(a.sub('music'));
      await library.startScan();
      await waitForScan(a.core);
      await SyncRepository(a.core).retryPending(); // 占位项现在能解析了
      final report = await l2.plan();
      expect(report.alreadyLocal, 1);
      expect(report.queued, 0);
      expect(await DownloadRepository(a.core).list(), isEmpty);
    });

    test('服务器上没有的歌 → notOnServer；计费网络 → 推迟', () async {
      await scanHub();
      final l2 = await l1Synced();
      final deferred = await l2.plan(isMetered: true);
      expect(deferred.deferredMetered, 1);
      expect(await DownloadRepository(a.core).list(), isEmpty);

      // hub 的库清空后再规划：匹配不上。
      await hub.core.call('library.removeRoot', {
        'rootId': (await LibraryRepository(hub.core).roots()).single.id,
        'deleteTracks': true,
      });
      final none = await l2.plan();
      expect(none.notOnServer, 1);
      expect(none.queued, 0);
    });

    test('没标记随身携带的歌单 → 什么都不做', () async {
      await scanHub();
      await l1Synced();
      config.syncCarryPlaylists = [];
      final l2 = L2Sync(server, DownloadRepository(a.core),
          LibraryRepository(a.core), PlaylistRepository(a.core), config);
      final report = await l2.plan();
      expect(report.wanted, 0);
      expect(report.summary(), contains('没有标记'));
    });
  });

  group('hint / matching', () {
    test('hintFromTrackRef 拆三种格式', () {
      expect(hintFromTrackRef('cid:ab12'), {'contentId': 'ab12'});
      expect(hintFromTrackRef('src:jamendo:42'),
          {'sourceId': 'jamendo', 'remoteId': '42'});
      expect(hintFromTrackRef('fp:Artist|Album|Song|180'), {
        'albumArtist': 'Artist',
        'album': 'Album',
        'title': 'Song',
        'durationMs': 180000,
      });
      expect(hintFromTrackRef('garbage'), isNull);
      expect(hintFromTrackRef(''), isNull);
      expect(hintFromTrackRef(null), isNull);
    });

    test('matchHint：content_id → source+remote → 指纹（±2s）', () {
      final candidates = <Map<String, dynamic>>[
        {'id': '1', 'contentId': 'ab12', 'title': 'x'},
        {
          'id': '2',
          'sourceId': 'jamendo',
          'remoteId': '42',
          'title': 'y',
        },
        {
          'id': '3',
          'title': 'Song',
          'album': 'Album',
          'albumArtist': 'Artist',
          'durationMs': 180000,
        },
        {
          'id': '4',
          'title': 'Song',
          'album': 'Album',
          'albumArtist': 'Artist',
          'durationMs': 190000,
        },
      ];
      expect(matchHint({'contentId': 'ab12'}, candidates)?['id'], '1');
      expect(
          matchHint(
              {'sourceId': 'jamendo', 'remoteId': '42'}, candidates)?['id'],
          '2');
      expect(
          matchHint({
            'title': 'Song',
            'album': 'Album',
            'albumArtist': 'Artist',
            'durationMs': 181500
          }, candidates)?['id'],
          '3');
      // 时长差 9s：只看标题 / 专辑会撞上 4，但指纹要求 ±2s，所以谁都不中。
      expect(
          matchHint({
            'title': 'Song',
            'album': 'Album',
            'albumArtist': 'Artist',
            'durationMs': 181500
          }, [
            candidates[3]
          ]),
          isNull);
      // 专辑不同不中。
      expect(
          matchHint({
            'title': 'Song',
            'album': 'Other',
            'albumArtist': 'Artist',
            'durationMs': 180000
          }, candidates),
          isNull);
    });

    test('extensionOfServerTrack：format 优先，其次 path，兜底 flac', () {
      expect(
          extensionOfServerTrack({'format': 'FLAC', 'path': 'a/b.c'}), 'flac');
      expect(extensionOfServerTrack({'format': '', 'path': 'x/y.MP3'}), 'mp3');
      expect(extensionOfServerTrack({'format': 'weird ext', 'path': 'noext'}),
          'flac');
    });
  });
}
