// 投递箱引擎（design.md §19.10.10）对着真核心 + 内存网盘跑：两台设备怎么经同一个
// 位置同步、位置连不上怎么记、对端整理后留下的缺口怎么补、库还原后怎么换身份、
// 台账里「在哪些位置上见过这台设备」怎么维护（§19.14）。创建 / 加入（§19.10.3）
// 顺带跑一遍。合并规则本身在 mailbox_repository_test 和
// core/tests/test_sync_mailbox.cpp。
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:yinxia/app_version.dart';
import 'package:yinxia/config/app_config.dart';
import 'package:yinxia/core/ffi/core_methods.dart';
import 'package:yinxia/features/library/data/library_repository.dart';
import 'package:yinxia/features/playlist/data/playlist_repository.dart';
import 'package:yinxia/features/sync/data/mailbox_key_store.dart';
import 'package:yinxia/features/sync/data/mailbox_repository.dart';
import 'package:yinxia/features/sync/mailbox_catalog.dart';
import 'package:yinxia/features/sync/mailbox_engine.dart';
import 'package:yinxia/features/sync/mailbox_layout.dart';
import 'package:yinxia/features/sync/mailbox_locations.dart';
import 'package:yinxia/features/sources/gdrive_provider.dart';
import 'package:yinxia/features/sync/mailbox_setup.dart';

import '../../core_test_util.dart';
import '../sources/fake_drive_server.dart';
import '../sources/fake_storage_provider.dart';

const _passphrase = 'correct horse battery staple';

class _FixedLocations implements SyncLocationSource {
  _FixedLocations(this._locations);
  final List<SyncLocation> _locations;

  @override
  Future<List<SyncLocation>> locations({bool includeUnused = false}) async =>
      _locations;
}

class _MemoryKeys implements MailboxKeyStore {
  StoredMailboxKey? value;

  @override
  Future<StoredMailboxKey?> read() async => value;
  @override
  Future<void> write(StoredMailboxKey v) async => value = v;
  @override
  Future<void> clear() async => value = null;
}

/// 一台「设备」：一个真核心 + 一首歌 + 自己的密钥存储和配置。
class _Device {
  _Device(this.fixture, this.song, this.keys, this.config)
      : repo = MailboxRepository(fixture.core),
        playlists = PlaylistRepository(fixture.core);

  final CoreFixture fixture;
  final String song;
  final _MemoryKeys keys;
  final AppConfig config;
  final MailboxRepository repo;
  final PlaylistRepository playlists;

  static Future<_Device> open() async {
    final f = await CoreFixture.open();
    final music = f.sub('music');
    writeWav('$music${Platform.pathSeparator}Ann${Platform.pathSeparator}One'
        '${Platform.pathSeparator}01.wav');
    final library = LibraryRepository(f.core);
    await library.addRoot(music);
    await library.startScan();
    await waitForScan(f.core);
    final song = (await library.queryTracks()).items.single.id;
    return _Device(f, song, _MemoryKeys(), AppConfig.forTesting());
  }

  MailboxSetup get setup =>
      MailboxSetup(repo: repo, keys: keys, config: config);

  MailboxEngine engine(List<SyncLocation> locations) => MailboxEngine(
        repo: repo,
        locations: _FixedLocations(locations),
        keys: keys,
        config: config,
        platform: 'windows',
      );
}

SyncLocation _location(String id, FakeStorageProvider provider,
        {String name = 'NAS'}) =>
    SyncLocation(
        id: id,
        displayName: name,
        kind: 'webdav',
        config: const {},
        provider: provider);

String _deviceDir(String libraryId, String deviceId) => MailboxLayout.deviceDir(
    MailboxLayout.libraryDir('.yinxia-sync', libraryId), deviceId);

void main() {
  group('mailbox engine',
      skip: coreLibraryAvailable ? null : kNoCoreLibraryReason, () {
    test('两台设备经同一个位置同步收藏和歌单；仅本机歌单不出来', () async {
      final nas = FakeStorageProvider();
      final loc = _location('acct-nas', nas);
      final a = await _Device.open();
      final b = await _Device.open();

      final libraryId = await a.setup.create(_passphrase, [loc]);
      expect(a.config.syncMode, SyncMode.mailbox);
      expect(
          MailboxSetup.libraryIdOf(
              utf8.decode(nas.files['.yinxia-sync/v1/library.json']!)),
          libraryId);
      expect(a.keys.value?.libraryId, libraryId);
      expect((await a.repo.status()).hasKey, isTrue);

      await a.playlists.setFavorite(a.song, true);
      final road = await a.playlists.create('Road');
      await a.playlists.addItems(road, [a.song]);
      await a.playlists.create('Secret', localOnly: true);

      final reportA = await a.engine([loc]).syncOnce();
      expect(reportA.pushed, 3, reason: '收藏 + 歌单 + 条目；仅本机歌单不发布');
      expect(reportA.locations.single.ok, isTrue);
      final devA = (await a.repo.status()).deviceId;
      final dirA = _deviceDir(libraryId, devA);
      expect(nas.names(dirA), hasLength(2));
      expect(nas.names(dirA), contains('device.yxs'));
      final meta = await a.repo.openMeta(
          author: devA,
          name: MailboxLayout.deviceMeta,
          data: base64Encode(nas.files['$dirA/device.yxs']!));
      expect(meta['name'], '音匣');
      expect(meta['platform'], 'windows');
      expect(meta['app'], appVersion);
      // 还没有对端：不写 cursors.yxs
      expect(nas.names(dirA), isNot(contains('cursors.yxs')));

      expect(await b.setup.join('wrong password', [loc]), isFalse);
      expect(b.keys.value, isNull, reason: '口令错不落密钥');
      expect(await b.setup.join(_passphrase, [loc]), isTrue);
      final reportB = await b.engine([loc]).syncOnce();
      expect(reportB.pulled, 3);
      expect(reportB.applied, 3);
      expect(reportB.pushed, 0, reason: '拉下来的不回声进本机 change_log');
      expect((await b.playlists.favorites()).items.map((f) => f.trackId),
          [b.song]);
      expect((await b.playlists.list()).map((p) => p.name), ['Road']);
      expect((await b.playlists.items(road)).single.trackId, b.song);
      final peer = (await b.repo.peers()).single;
      expect(peer.deviceId, devA);
      expect(peer.name, '音匣');
      expect(peer.platform, 'windows');
      expect(peer.lastSeq, greaterThan(0));
      expect(peer.lastSeenAt, greaterThan(0));
      expect(peer.locations, ['acct-nas'], reason: '在 NAS 上见到它的');
      final devB = (await b.repo.status()).deviceId;
      expect(nas.names(_deviceDir(libraryId, devB)), contains('cursors.yxs'));

      // 第二轮：A 读到 B 的 cursors.yxs（B 读到了 A 的哪里）；自己只重写
      // device.yxs 和第一次有的 cursors.yxs，不再写分段。
      nas.writes.clear();
      final again = await a.engine([loc]).syncOnce();
      expect(again.pushed, 0);
      expect(again.pulled, 0);
      expect(nas.writes,
          unorderedEquals(['$dirA/device.yxs', '$dirA/cursors.yxs']));
      final peerB = (await a.repo.peers()).single;
      expect(peerB.deviceId, devB);
      expect(peerB.ackedSeq, peer.lastSeq);
      expect(peerB.locations, ['acct-nas']);
      expect(a.config.syncLastSyncAt, greaterThan(0));
      expect(again.summary(), '已是最新，没有需要同步的变更。');
    });

    test('设备卡片带着本机的播放状态，对端读到之后接得上；关掉「播放记录不上传」就不带', () async {
      final nas = FakeStorageProvider();
      final loc = _location('acct-nas', nas);
      final a = await _Device.open();
      final b = await _Device.open();
      final libraryId = await a.setup.create(_passphrase, [loc]);
      expect(await b.setup.join(_passphrase, [loc]), isTrue);
      final devA = (await a.repo.status()).deviceId;
      final dirA = _deviceDir(libraryId, devA);
      Future<Map<String, dynamic>> cardOfA() => a.repo.openMeta(
          author: devA,
          name: MailboxLayout.deviceMeta,
          data: base64Encode(nas.files['$dirA/device.yxs']!));

      // 还没播过：卡片里没有这个键。
      final engineA = a.engine([loc]);
      await engineA.syncOnce();
      expect((await cardOfA()).containsKey('nowPlaying'), isFalse);
      expect(engineA.relayPublishedAt, greaterThan(0));

      expect(
          await a.repo.setNowPlaying(
              trackId: a.song,
              positionMs: 40000,
              playing: true,
              durationMs: 200000,
              queueIds: [a.song]),
          isTrue);
      await engineA.syncOnce();
      final card = await cardOfA();
      expect(card['nowPlaying']['playing'], isTrue);
      expect(card['nowPlaying']['positionMs'], 40000);
      // 记录里是曲目线索，不是本机的 id。
      expect(card['nowPlaying']['track'], isA<Map<String, dynamic>>());

      // B 读到 A 的卡片：落进 A 的行，并对到 B 库里的同一首歌。
      await b.engine([loc]).syncOnce();
      final peer = (await b.repo.listNowPlaying())
          .items
          .singleWhere((i) => i.deviceId == devA);
      expect(peer.mine, isFalse);
      expect(peer.name, '音匣');
      expect(peer.trackId, b.song);
      expect(peer.playing, isTrue);
      final resolved = await b.repo.resolveNowPlaying(devA);
      expect(resolved.trackId, b.song);
      expect(resolved.queueIds, [b.song]);
      // B 自己没播过：它的卡片不带这个键。
      final devB = (await b.repo.status()).deviceId;
      final cardB = await b.repo.openMeta(
          author: devB,
          name: MailboxLayout.deviceMeta,
          data: base64Encode(
              nas.files['${_deviceDir(libraryId, devB)}/device.yxs']!));
      expect(cardB.containsKey('nowPlaying'), isFalse);

      // 关掉「播放记录不上传」：卡片不再带（下一轮就把旧的换掉），对端把它那一行删掉。
      a.config.syncShareHistory = false;
      await engineA.syncOnce();
      expect((await cardOfA()).containsKey('nowPlaying'), isFalse);
      await b.engine([loc]).syncOnce();
      expect(
          (await b.repo.listNowPlaying())
              .items
              .where((i) => i.deviceId == devA),
          isEmpty);
    });

    test('对端台账记下「在哪些位置上见过这台设备」；没列到的位置上原先记着的留着', () async {
      // A 只往 NAS 上发布，C 只往 U 盘上发布，B 两处都用：B 得记得 A 在 NAS、
      // C 在 U 盘，设置页才能提示「它们没有共同的同步位置」。
      final nas = FakeStorageProvider();
      final usb = FakeStorageProvider();
      final locNas = _location('acct-nas', nas, name: 'NAS');
      final locUsb = _location('acct-usb', usb, name: 'U盘');
      final a = await _Device.open();
      final c = await _Device.open();
      final b = await _Device.open();
      final libraryId = await a.setup.create(_passphrase, [locNas, locUsb]);
      expect(await c.setup.join(_passphrase, [locUsb]), isTrue);
      expect(await b.setup.join(_passphrase, [locNas]), isTrue);
      await a.playlists.setFavorite(a.song, true);
      await c.playlists.setFavorite(c.song, true);
      await a.engine([locNas]).syncOnce();
      await c.engine([locUsb]).syncOnce();
      final devA = (await a.repo.status()).deviceId;
      final devC = (await c.repo.status()).deviceId;
      Future<Map<String, List<String>>> seenAt() async => {
            for (final p in await b.repo.peers()) p.deviceId: p.locations,
          };

      final engine = b.engine([locNas, locUsb]);
      await engine.syncOnce();
      expect(await seenAt(), {
        devA: ['acct-nas'],
        devC: ['acct-usb']
      });

      // U 盘这一轮连不上：没去列它的设备目录，C 的记录原样留着。
      usb.offline = true;
      await engine.syncOnce();
      expect(await seenAt(), {
        devA: ['acct-nas'],
        devC: ['acct-usb']
      });

      // U 盘回来了、上面已经没有 C 的目录（C 退出时清掉了）：记录删掉，台账行留着。
      usb.offline = false;
      final dirC = _deviceDir(libraryId, devC);
      usb.files.removeWhere((path, _) => path.startsWith('$dirC/'));
      usb.dirs.remove(dirC);
      await engine.syncOnce();
      final gone = (await b.repo.peers()).firstWhere((p) => p.deviceId == devC);
      expect(gone.locations, isEmpty);
      expect(gone.name, '音匣', reason: '台账行本身不清');

      // C 又回来发布：重新记上。
      await c.engine([locUsb]).syncOnce();
      await engine.syncOnce();
      expect((await seenAt())[devC], ['acct-usb']);
    });

    test('一个位置连不上只记到它头上；全部连不上三轮 → 黄色，恢复后清掉', () async {
      final online = FakeStorageProvider();
      final offline = FakeStorageProvider()..offline = true;
      final loc1 = _location('acct-1', online, name: 'NAS');
      final loc2 = _location('acct-2', offline, name: 'U盘');
      final a = await _Device.open();
      await a.setup.create(_passphrase, [loc1]);
      await a.playlists.setFavorite(a.song, true);

      final engine = a.engine([loc1, loc2]);
      final report = await engine.syncOnce();
      expect(report.locations.map((l) => l.ok), [true, false]);
      expect(report.locations[1].error, '网盘离线');
      expect(report.locations[1].displayName, 'U盘');
      expect(report.pushed, 1);
      expect(report.summary(), '发送 1 条，「U盘」连不上');
      expect(engine.unreachable, isFalse);
      expect(a.config.syncLastSyncAt, greaterThan(0));

      a.config.syncLastSyncAt = 0;
      online.offline = true;
      for (var i = 0; i < kUnreachableRounds; i++) {
        final r = await engine.syncOnce();
        expect(r.locations.every((l) => !l.ok), isTrue);
        expect(r.summary(), '2 个同步位置连不上');
      }
      expect(engine.unreachable, isTrue);
      expect(a.config.syncLastSyncAt, 0, reason: '一个位置都没成功不算同步过');

      online.offline = false;
      await engine.syncOnce();
      expect(engine.unreachable, isFalse);

      // 一个同步位置都没勾：不算「连不上」。
      final none = a.engine([]);
      for (var i = 0; i < kUnreachableRounds; i++) {
        await none.syncOnce();
      }
      expect(none.unreachable, isFalse);
    });

    test('对端整理后留下的缺口用快照补齐', () async {
      final nas = FakeStorageProvider();
      final loc = _location('acct-nas', nas);
      final a = await _Device.open();
      final b = await _Device.open();
      final libraryId = await a.setup.create(_passphrase, [loc]);
      await b.setup.join(_passphrase, [loc]);

      await a.playlists.setFavorite(a.song, true);
      await a.engine([loc]).syncOnce();
      final first = await b.engine([loc]).syncOnce();
      expect(first.applied, 1);
      final devA = (await a.repo.status()).deviceId;
      final dirA = _deviceDir(libraryId, devA);
      final to1 = (await b.repo.peers()).single.lastSeq;

      await a.playlists.create('Road');
      await a.engine([loc]).syncOnce();
      expect(nas.names(dirA).where((n) => n.startsWith('seg-')), hasLength(2));

      // 模拟 A 那边整理过：合了一份快照，旧分段删了。B 只读到 to1，下一段从 to1+1
      // 起——按文件看是缺口，要靠快照把中间补上。
      final snap = await a.repo.snapshot();
      nas.files['$dirA/${snap.name}'] = base64Decode(snap.data);
      for (final name in nas.names(dirA).where((n) => n.startsWith('seg-'))) {
        nas.files.remove('$dirA/$name');
      }
      final report = await b.engine([loc]).syncOnce();
      expect(report.applied, 1, reason: '快照里只有歌单那条是新的');
      expect(report.pulled, 1, reason: '收藏那条在游标之前，整条跳过，不算收到');
      expect((await b.playlists.list()).map((p) => p.name), ['Road']);
      expect((await b.repo.peers()).single.lastSeq, snap.upTo);
      expect(snap.upTo, greaterThan(to1));

      // 快照把游标对齐到 upTo 之后再读分段：快照之后的新分段照常应用。
      await a.playlists.rename((await a.playlists.list()).single.id, 'Trip');
      await a.engine([loc]).syncOnce();
      await b.engine([loc]).syncOnce();
      expect((await b.playlists.list()).map((p) => p.name), ['Trip']);
    });

    test('位置上的分段比本机新 → 库被还原过，换设备 id 重发', () async {
      final nas = FakeStorageProvider();
      final loc = _location('acct-nas', nas);
      final a = await _Device.open();
      final libraryId = await a.setup.create(_passphrase, [loc]);
      final devA = (await a.repo.status()).deviceId;
      final dirA = _deviceDir(libraryId, devA);
      // 别人从备份还原之前，这个位置上有本机（旧身份）发的、seq 比现在还新的分段。
      nas.files['$dirA/seg-000000000100-000000000200.yxs'] = Uint8List(8);
      await a.playlists.setFavorite(a.song, true);

      final engine = a.engine([loc]);
      final report = await engine.syncOnce();
      expect(report.locations.single.ok, isTrue);
      expect(report.pushed, 1);
      final rotated = await a.repo.status();
      expect(rotated.deviceId, isNot(devA));
      expect(rotated.retiredDeviceIds, [devA]);
      final dirNew = _deviceDir(libraryId, rotated.deviceId);
      expect(nas.names(dirNew), contains('device.yxs'));
      expect(
          nas.names(dirNew).where((n) => n.startsWith('seg-')), hasLength(1));
      expect(nas.names(dirA), ['seg-000000000100-000000000200.yxs'],
          reason: '旧目录是旧身份发的，不动');

      // 发布进度比本机最新 seq 还大（进度在、库倒退了）：同样换身份。
      await a.repo.setPubCursor('acct-nas', 999999);
      await engine.syncOnce();
      final again = await a.repo.status();
      expect(again.deviceId, isNot(rotated.deviceId));
      expect(again.retiredDeviceIds, [devA, rotated.deviceId]);
      expect((await a.repo.pubCursor('acct-nas')).seq, lessThan(999999));
    });

    test('Google Drive 位置：同步数据落在 appDataFolder/yinxia-sync 下，两台设备照常同步',
        () async {
      // 引擎眼里 Drive 和 WebDAV 没区别，只是路径的第一段换成了 appDataFolder；
      // 这里对着真的 GoogleDriveProvider + 假 Drive 接口跑一遍（§19.14 落地注）。
      final drive = await FakeDriveServer.start();
      addTearDown(drive.close);
      final provider = GoogleDriveProvider(
          ({required forceRefresh}) async => 'token',
          endpoint: drive.endpoint,
          uploadEndpoint: drive.uploadEndpoint);
      addTearDown(provider.close);
      final loc = SyncLocation(
          id: 'acct-drive',
          displayName: 'Drive',
          kind: 'gdrive',
          config: const {},
          provider: provider);
      expect(loc.home, 'appDataFolder/yinxia-sync');

      final a = await _Device.open();
      final libraryId = await a.setup.create(_passphrase, [loc]);
      expect(
          utf8.decode(
              drive.bytes('appDataFolder/yinxia-sync/v1/library.json')!),
          contains(libraryId));
      await a.playlists.setFavorite(a.song, true);
      expect((await a.engine([loc]).syncOnce()).pushed, 1);
      final devA = (await a.repo.status()).deviceId;
      final dirA = 'appDataFolder/yinxia-sync/v1/lib-$libraryId/devices/$devA';
      expect(drive.names(dirA), contains('device.yxs'));
      expect(
          drive.names(dirA)!.where((n) => n.startsWith('seg-')), hasLength(1));

      final b = await _Device.open();
      expect(await b.setup.join(_passphrase, [loc]), isTrue);
      expect((await b.engine([loc]).syncOnce()).applied, 1);
      expect((await b.playlists.favorites()).items.map((f) => f.trackId),
          [b.song]);
      // 音乐文件夹那一侧一个请求都没发。
      expect(drive.requests.where((r) => r.contains('spaces=drive')), isEmpty);
    });

    test('没加入同步库时一轮直接报没设置；同步模式关闭时引擎照常能跑', () async {
      final a = await _Device.open();
      final engine = a.engine([_location('acct', FakeStorageProvider())]);
      await expectLater(engine.syncOnce(), throwsA(isA<MailboxNotSetUp>()));
      expect(a.config.syncLastSyncAt, 0);
      expect(engine.progress.value, isNull);
    });

    test('同步过程通过 progress 与 onLog 报告阶段，结束或失败后 progress 归零', () async {
      final nas = FakeStorageProvider();
      final loc = _location('acct-nas', nas);
      final a = await _Device.open();
      await a.setup.create(_passphrase, [loc]);
      await a.playlists.setFavorite(a.song, true);

      final stages = <String?>[];
      final logs = <String>[];
      final engine = MailboxEngine(
        repo: a.repo,
        locations: _FixedLocations([loc]),
        keys: a.keys,
        config: a.config,
        platform: 'android',
        onLog: logs.add,
      );
      engine.progress.addListener(() => stages.add(engine.progress.value));

      await engine.syncOnce();
      expect(engine.progress.value, isNull);
      expect(stages.whereType<String>(), isNotEmpty);
      expect(stages.last, isNull);
      expect(logs.any((l) => l.contains('开始同步')), isTrue);
      expect(logs.any((l) => l.contains('本轮完成')), isTrue);
      engine.dispose();
    });

    test('新设备首次拉取（last == 0）若对端已有快照，直接走快照而非逐段下载旧分段', () async {
      final nas = FakeStorageProvider();
      final loc = _location('acct-nas', nas);
      final a = await _Device.open();
      final libraryId = await a.setup.create(_passphrase, [loc]);
      await a.playlists.setFavorite(a.song, true);
      await a.engine([loc]).syncOnce();
      final devA = (await a.repo.status()).deviceId;
      final dirA = _deviceDir(libraryId, devA);
      // 额外放一份涵盖当前 seq 的快照，验证新设备直接消费快照而非历史分段。
      final snap = await a.repo.snapshot();
      nas.files['$dirA/${snap.name}'] = base64Decode(snap.data);

      final logs = <String>[];
      final b = await _Device.open();
      await b.setup.join(_passphrase, [loc]);
      final engineB = MailboxEngine(
        repo: b.repo,
        locations: _FixedLocations([loc]),
        keys: b.keys,
        config: b.config,
        platform: 'android',
        onLog: logs.add,
      );
      final report = await engineB.syncOnce();
      expect(report.applied, greaterThanOrEqualTo(1));
      expect((await b.playlists.favorites()).items.map((f) => f.trackId),
          [b.song]);
      expect(logs.any((l) => l.contains('使用快照 ${snap.name}')), isTrue);
      engineB.dispose();
    });

    test('对端有多段分段时并发下载并按序合并，同时报告分段级进度', () async {
      final nas = FakeStorageProvider();
      final loc = _location('acct-nas', nas);
      final a = await _Device.open();
      await a.setup.create(_passphrase, [loc]);
      final engineA = a.engine([loc]);
      // 制造 3 段连续分段（每轮产生一个新分段）。
      await a.playlists.create('List 1');
      await engineA.syncOnce();
      await a.playlists.create('List 2');
      await engineA.syncOnce();
      await a.playlists.create('List 3');
      await engineA.syncOnce();
      engineA.dispose();

      final b = await _Device.open();
      await b.setup.join(_passphrase, [loc]);
      final stages = <String?>[];
      final engineB = MailboxEngine(
        repo: b.repo,
        locations: _FixedLocations([loc]),
        keys: b.keys,
        config: b.config,
        platform: 'android',
      );
      engineB.progress.addListener(() => stages.add(engineB.progress.value));
      final report = await engineB.syncOnce();
      expect(report.applied, greaterThanOrEqualTo(3));
      final names = (await b.playlists.list()).map((p) => p.name).toSet();
      expect(names, containsAll(['List 1', 'List 2', 'List 3']));
      expect(
          stages.whereType<String>().any((s) => s.contains('第 1/3 段')), isTrue);
      expect(engineB.progress.value, isNull);
      engineB.dispose();
    });

    test('对端只有空快照 snap-000000000000.yxs 时不重复下载与合入', () async {
      final nas = FakeStorageProvider();
      final loc = _location('acct-nas', nas);
      final a = await _Device.open();
      final libraryId = await a.setup.create(_passphrase, [loc]);
      await a.engine([loc]).syncOnce();
      final devA = (await a.repo.status()).deviceId;
      final dirA = _deviceDir(libraryId, devA);

      // 模拟空设备（seq == 0）打出的 snap-000000000000.yxs（放不可解占位字节，
      // 一旦引擎尝试读取或合入就会报错或打「使用快照」日志）。
      nas.files['$dirA/snap-000000000000.yxs'] =
          Uint8List.fromList([0, 1, 2, 3]);

      final logs = <String>[];
      final b = await _Device.open();
      await b.setup.join(_passphrase, [loc]);
      final engineB = MailboxEngine(
        repo: b.repo,
        locations: _FixedLocations([loc]),
        keys: b.keys,
        config: b.config,
        platform: 'android',
        onLog: logs.add,
      );

      final r1 = await engineB.syncOnce();
      final r2 = await engineB.syncOnce();
      expect(r1.pulled, 0);
      expect(r1.applied, 0);
      expect(r2.pulled, 0);
      expect(r2.applied, 0);
      expect(logs.any((l) => l.contains('使用快照')), isFalse);
      engineB.dispose();
    });

    test('Google Drive 同步自动导入对端 catalog.yxs 曲库清单，新设备免全量扫描并立刻挂回收藏', () async {
      final drive = await FakeDriveServer.start();
      addTearDown(drive.close);
      final providerA = GoogleDriveProvider(
          ({required forceRefresh}) async => 'token',
          endpoint: drive.endpoint,
          uploadEndpoint: drive.uploadEndpoint);
      final providerB = GoogleDriveProvider(
          ({required forceRefresh}) async => 'token',
          endpoint: drive.endpoint,
          uploadEndpoint: drive.uploadEndpoint);
      addTearDown(providerA.close);
      addTearDown(providerB.close);

      // 设备 A（模拟 PC）：拥有 Google Drive 账号、远程曲库并已发布 catalog.yxs + 收藏。
      final a = await _Device.open();
      final acctA = (await a.fixture.core.call(CoreMethods.accountUpsert, {
        'kind': 'gdrive',
        'identity': 'user@example.com',
        'displayName': 'Google Drive',
        'config': const <String, Object?>{},
      }))['id'] as String;
      final locA = SyncLocation(
        id: acctA,
        displayName: 'Drive',
        kind: 'gdrive',
        config: const {},
        provider: providerA,
      );
      final libraryId = await a.setup.create(_passphrase, [locA]);
      final devA = (await a.repo.status()).deviceId;

      // 通过 importCatalog 给设备 A 灌入 1 个 Drive 目录与 1 首歌，再收藏它。
      await a.repo.importDriveCatalog(acctA, {
        'updatedAt': 1700000100000,
        'roots': [
          {
            'id': 'r-gd-1',
            'kind': 'gdrive',
            'path': 'gdrive://folder/gd_music_dir',
            'displayName': '云端音乐',
            'locator': 'gd_music_dir',
            'priority': 30,
            'addedAt': 1700000000000,
          },
        ],
        'tracks': [
          {
            'id': 't-gd-1',
            'rootId': 'r-gd-1',
            'path': '周杰伦/晴天.flac',
            'locator': 'gd_file_qingtian',
            'title': '晴天',
            'artist': '周杰伦',
            'album': '叶惠美',
            'albumArtist': '周杰伦',
            'durationMs': 269000,
            'format': 'flac',
            'size': 30000000,
            'mtime': 1700000050000,
          },
        ],
      });
      final libA = LibraryRepository(a.fixture.core);
      final gdTrackA = (await libA.queryTracks())
          .items
          .singleWhere((t) => t.locator == 'gd_file_qingtian');
      await a.playlists.setFavorite(gdTrackA.id, true);

      final engineA = MailboxEngine(
        repo: a.repo,
        locations: _FixedLocations([locA]),
        keys: a.keys,
        config: a.config,
        platform: 'windows',
        buildCatalog: (accountId, nowMs) => buildDriveCatalog(
          libA,
          accountId: accountId,
          nowMs: nowMs,
        ),
      );
      await engineA.syncOnce();
      engineA.dispose();

      // 确认设备 A 已经上传了 catalog.yxs。
      final dirA = 'appDataFolder/yinxia-sync/v1/lib-$libraryId/devices/$devA';
      expect(drive.names(dirA), contains('catalog.yxs'));

      // 设备 B（模拟全新手机）：空本地库 + 已连同一个 Google Drive 账号，从未跑过远程扫描。
      final fixtureB = await CoreFixture.open();
      final repoB = MailboxRepository(fixtureB.core);
      final libB = LibraryRepository(fixtureB.core);
      final playlistsB = PlaylistRepository(fixtureB.core);
      final keysB = _MemoryKeys();
      final cfgB = AppConfig.forTesting();
      final acctB = (await fixtureB.core.call(CoreMethods.accountUpsert, {
        'kind': 'gdrive',
        'identity': 'user@example.com',
        'displayName': 'Google Drive',
        'config': const <String, Object?>{},
      }))['id'] as String;
      final locB = SyncLocation(
        id: acctB,
        displayName: 'Drive',
        kind: 'gdrive',
        config: const {},
        provider: providerB,
      );
      final setupB = MailboxSetup(repo: repoB, keys: keysB, config: cfgB);
      expect(await setupB.join(_passphrase, [locB]), isTrue);

      final logsB = <String>[];
      final engineB = MailboxEngine(
        repo: repoB,
        locations: _FixedLocations([locB]),
        keys: keysB,
        config: cfgB,
        platform: 'android',
        onLog: logsB.add,
      );
      final r1 = await engineB.syncOnce();
      expect(r1.pending, 0, reason: '导入 catalog.yxs 后 retryPending 应立刻解开收藏');
      final tracksB = (await libB.queryTracks()).items;
      expect(tracksB, hasLength(1));
      expect(tracksB.single.title, '晴天');
      expect(tracksB.single.locator, 'gd_file_qingtian');
      expect((await playlistsB.favorites()).items.map((f) => f.trackId),
          [tracksB.single.id]);
      expect(logsB.any((l) => l.contains('导入云端曲库清单（新根 1，导入 1 首')), isTrue);

      // 第二轮同步：catalog.yxs 没变，不再重复导入。
      logsB.clear();
      await engineB.syncOnce();
      expect(logsB.any((l) => l.contains('导入云端曲库清单')), isFalse);
      engineB.dispose();
    });
  });

  group('mergePeerLocations', () {
    test('列到了的位置按实际结果改写，没列到的位置原先记着的留着', () {
      const known = ['nas', 'usb'];
      // 两处都列到了：NAS 上有、U 盘上没了。
      expect(mergePeerLocations(known, ['nas'], {'nas', 'usb'}), ['nas']);
      // 只列到了 U 盘（NAS 连不上）：NAS 上的记录不动，U 盘上这次没见到。
      expect(mergePeerLocations(known, [], {'usb'}), ['nas']);
      // 只列到了 NAS，U 盘上这次见到的不可能发生，但 NAS 上见到了就该在。
      expect(mergePeerLocations(known, ['nas'], {'nas'}), ['nas', 'usb']);
      // 一处都没列到：原样。
      expect(mergePeerLocations(known, [], {}), known);
    });

    test('新见到的位置加进去，结果按账号 id 排序、不重复', () {
      expect(mergePeerLocations(['usb'], ['nas', 'usb'], {'nas', 'usb'}),
          ['nas', 'usb']);
      expect(mergePeerLocations(['b', 'a'], ['c'], {'c'}), ['a', 'b', 'c']);
    });
  });
}
