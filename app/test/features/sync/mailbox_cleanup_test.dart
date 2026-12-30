// 清理旧同步数据（design.md §19.10.3 / §19.14）：扫的时候哪些算「可以删」、哪些
// 位置跳过；删的时候只删点到的，服务器不肯整棵删时从里往外删。逻辑对着内存网盘
// 测；最后一条走真核心，验「删了本机的目录要把发布进度清零」。
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:yinxia/config/app_config.dart';
import 'package:yinxia/features/playlist/data/playlist_repository.dart';
import 'package:yinxia/features/sync/data/mailbox_key_store.dart';
import 'package:yinxia/features/sync/data/mailbox_repository.dart';
import 'package:yinxia/features/sync/mailbox_cleanup.dart';
import 'package:yinxia/features/sync/mailbox_engine.dart';
import 'package:yinxia/features/sync/mailbox_layout.dart';
import 'package:yinxia/features/sync/mailbox_locations.dart';
import 'package:yinxia/features/sync/mailbox_setup.dart';
import 'package:yinxia/features/sources/storage_provider.dart';

import '../../core_test_util.dart';
import '../sources/fake_storage_provider.dart';

const _v1 = '.yinxia-sync/v1';
const _passphrase = 'correct horse battery staple';

SyncLocation _loc(String id, FakeStorageProvider? provider,
        {String name = 'NAS'}) =>
    SyncLocation(
        id: id,
        displayName: name,
        kind: 'webdav',
        config: const {},
        provider: provider);

/// 在网盘上放一个文件（顺手把目录建出来）。
Future<void> _put(FakeStorageProvider p, String path) async {
  await p.mkdirs(path.substring(0, path.lastIndexOf('/')));
  await p.writeFile(path, Uint8List.fromList([1]));
}

/// 位置上的 library.json 指向某个同步库。
Future<void> _manifest(FakeStorageProvider p, String libraryId) async {
  await p.mkdirs(_v1);
  await p.writeFile(
      '$_v1/library.json',
      Uint8List.fromList(
          utf8.encode('{"format":"yinxia-sync","libraryId":"$libraryId"}')));
}

/// 某台设备在某个库里的目录（放一个文件让它「存在」）。
Future<void> _device(
        FakeStorageProvider p, String libraryId, String deviceId) =>
    _put(
        p,
        '${MailboxLayout.libraryDir('.yinxia-sync', libraryId)}'
        '/devices/$deviceId/device.yxs');

Future<CleanupPlan> _scan(List<SyncLocation> locations,
        {required String myLibraryId,
        required Set<String> myDeviceIds,
        bool hasKey = true}) =>
    scanMailboxCleanup(
        locations: locations,
        myLibraryId: myLibraryId,
        myDeviceIds: myDeviceIds,
        hasKey: hasKey);

class _ReadOnly extends FakeStorageProvider {
  @override
  StorageCaps get caps => const StorageCaps(
      canWrite: false, rangeRead: true, maxConcurrent: 1, requestsPerSec: 1);

  @override
  StorageException? get writeBlocked =>
      const StorageException(StorageErrorCode.unsupported, '这个网盘只读');
}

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

void main() {
  group('清理旧同步数据：对着内存网盘', () {
    test('重新创建同步库之后：旧库整个目录列出来；现在的库、library.json 和别的目录不动', () async {
      final nas = FakeStorageProvider();
      await _manifest(nas, 'new');
      await _device(nas, 'new', 'me');
      await _device(nas, 'old', 'x1');
      await _device(nas, 'old', 'x2');
      // 不是同步数据的东西（别人放的目录）不碰。
      await _put(nas, '$_v1/photos/a.jpg');

      final plan = await _scan([_loc('nas', nas)],
          myLibraryId: 'new', myDeviceIds: {'me'});
      expect(plan.skipped, isEmpty);
      expect(plan.clearsPublishCursors, isFalse);
      final target = plan.targets.single;
      expect(target.kind, CleanupTargetKind.oldLibrary);
      expect(target.displayName, 'NAS');
      expect(target.paths, ['$_v1/lib-old']);
      expect(target.deviceCount, 2);

      final report = await runMailboxCleanup(plan);
      expect(report.deleted, 1);
      expect(report.clean, isTrue);
      expect(await nas.stat('$_v1/lib-old'), isNull);
      expect(await nas.stat('$_v1/lib-new/devices/me/device.yxs'), isNotNull);
      expect(await nas.stat('$_v1/library.json'), isNotNull);
      expect(await nas.stat('$_v1/photos/a.jpg'), isNotNull);
    });

    test('位置上的 library.json 还指着那个库：只删本机自己的目录，别人的不动', () async {
      // 本机换到了 lib-new，但「NAS」那处没跟着改（重新创建时没勾它）。
      final nas = FakeStorageProvider();
      await _manifest(nas, 'old');
      await _device(nas, 'old', 'me');
      await _device(nas, 'old', 'peer');
      await _device(nas, 'new', 'me');

      final plan = await _scan([_loc('nas', nas)],
          myLibraryId: 'new', myDeviceIds: {'me'});
      final target = plan.targets.single;
      expect(target.kind, CleanupTargetKind.ownDeviceDirs);
      expect(target.paths, ['$_v1/lib-old/devices/me']);
      expect(plan.clearsPublishCursors, isFalse,
          reason: '删的不是本机现在这个库里的，发布进度不用动');

      final report = await runMailboxCleanup(plan);
      expect(report.deleted, 1);
      expect(await nas.stat('$_v1/lib-old/devices/me'), isNull);
      expect(await nas.stat('$_v1/lib-old/devices/peer/device.yxs'), isNotNull);
      expect(await nas.stat('$_v1/lib-new/devices/me/device.yxs'), isNotNull);
    });

    test('退出同步之后：本机在最后那个库里的目录（含以前的身份）列出来，发布进度要清', () async {
      final nas = FakeStorageProvider();
      await _manifest(nas, 'mine');
      await _device(nas, 'mine', 'me');
      await _device(nas, 'mine', 'retired');
      await _device(nas, 'mine', 'peer');

      final plan = await _scan([_loc('nas', nas)],
          myLibraryId: 'mine', myDeviceIds: {'me', 'retired'}, hasKey: false);
      expect(plan.clearsPublishCursors, isTrue);
      final target = plan.targets.single;
      expect(target.kind, CleanupTargetKind.ownDeviceDirs);
      expect(target.paths,
          ['$_v1/lib-mine/devices/me', '$_v1/lib-mine/devices/retired']);
      expect(target.deviceCount, 2);

      final report = await runMailboxCleanup(plan);
      expect(report.deleted, 2);
      expect(report.clean, isTrue);
      expect(
          await nas.stat('$_v1/lib-mine/devices/peer/device.yxs'), isNotNull);
    });

    test('没授权 / 不能写 / 连不上的位置跳过并说明原因；别的位置照常', () async {
      final offline = FakeStorageProvider()..offline = true;
      final nas = FakeStorageProvider();
      await _device(nas, 'old', 'x1');

      final plan = await _scan(
          [
            _loc('none', null, name: 'U盘'),
            _loc('ro', _ReadOnly(), name: '只读盘'),
            _loc('off', offline, name: '离线盘'),
            _loc('nas', nas, name: 'NAS'),
          ],
          myLibraryId: 'new',
          myDeviceIds: const {});

      expect(plan.targets.single.displayName, 'NAS');
      expect(plan.skipped.map((s) => s.text), [
        '「U盘」这次没法检查：需要先在本机授权',
        '「只读盘」这次没法检查：这个网盘只读',
        '「离线盘」这次没法检查：网盘离线',
      ]);
    });

    test('服务器不肯整棵删：从里往外逐个删；写不进去的位置报「没删掉」', () async {
      final picky = FakeStorageProvider()..refuseNonEmptyDelete = true;
      await _manifest(picky, 'new');
      await _device(picky, 'old', 'x1');
      await _device(picky, 'old', 'x2');
      final plan = await _scan([_loc('picky', picky)],
          myLibraryId: 'new', myDeviceIds: const {});
      final report = await runMailboxCleanup(plan);
      expect(report.clean, isTrue);
      expect(await picky.stat('$_v1/lib-old'), isNull);
      expect(await picky.stat('$_v1/library.json'), isNotNull);

      final broken = FakeStorageProvider();
      await _device(broken, 'old', 'x1');
      broken.failWrites = true;
      final failed = await runMailboxCleanup(await _scan([_loc('b', broken)],
          myLibraryId: 'new', myDeviceIds: const {}));
      expect(failed.deleted, 0);
      expect(failed.failed.single.text, '「NAS」没删掉：写到一半断了');
      expect(
          await broken.stat('$_v1/lib-old/devices/x1/device.yxs'), isNotNull);
    });
  });

  group('清理旧同步数据：对着真核心', () {
    test('退出后清理：删掉本机的目录、发布进度清零；重新加入同一个库时把以前的变更重新发布',
        skip: coreLibraryAvailable ? null : kNoCoreLibraryReason, () async {
      final nas = FakeStorageProvider();
      final loc = _loc('acct-nas', nas);
      final fixture = await CoreFixture.open();
      final repo = MailboxRepository(fixture.core);
      final keys = _MemoryKeys();
      final config = AppConfig.forTesting();
      final setup = MailboxSetup(repo: repo, keys: keys, config: config);
      final engine = MailboxEngine(
          repo: repo,
          locations: _FixedLocations([loc]),
          keys: keys,
          config: config,
          platform: 'windows');
      addTearDown(engine.dispose);

      final libraryId = await setup.create(_passphrase, [loc]);
      await PlaylistRepository(fixture.core).create('Road');
      expect((await engine.syncOnce()).pushed, 1);
      final deviceId = (await repo.status()).deviceId;
      final myDir = MailboxLayout.deviceDir(
          MailboxLayout.libraryDir('.yinxia-sync', libraryId), deviceId);
      expect(nas.names(myDir), hasLength(2), reason: 'device.yxs + 一段分段');
      expect((await repo.pubCursor('acct-nas')).seq, greaterThan(0));

      // 退出：位置上的文件还在；「清理过」的标记清回去。
      config.syncLeftoverCleaned = true;
      await setup.leave();
      expect(config.syncLeftoverCleaned, isFalse);
      expect(nas.names(myDir), hasLength(2));

      final cleanup = MailboxCleanup(
          repo: repo, setup: setup, locations: _FixedLocations([loc]));
      final plan = await cleanup.scan();
      expect(plan.targets.single.kind, CleanupTargetKind.ownDeviceDirs);
      expect(plan.clearsPublishCursors, isTrue);
      final report = await cleanup.run(plan);
      expect(report.clean, isTrue);
      expect(nas.names(myDir), isEmpty);
      expect((await repo.pubCursor('acct-nas')).seq, 0);
      expect((await cleanup.scan()).isEmpty, isTrue, reason: '清过了再扫就没有了');

      // 重新加入同一个库：核心认得它，不会自己清发布进度——全靠清理时清的那一下。
      // 不清的话核心以为这一段已经发过了，别的设备永远读不到本机以前的收藏 / 歌单。
      expect(await setup.join(_passphrase, [loc]), isTrue);
      expect((await engine.syncOnce()).pushed, greaterThan(0));
      expect(nas.names(myDir).where((n) => n.startsWith('seg-')), hasLength(1));
      expect(nas.names(myDir), contains('device.yxs'));
    });

    test('removePeer：删除同步位置上旧对端设备目录并在本机移除记录，不影响本机已合并数据',
        skip: coreLibraryAvailable ? null : kNoCoreLibraryReason, () async {
      final nas = FakeStorageProvider();
      final loc = _loc('acct-nas', nas);
      final fixture = await CoreFixture.open();
      final repo = MailboxRepository(fixture.core);
      final keys = _MemoryKeys();
      final config = AppConfig.forTesting();
      final setup = MailboxSetup(repo: repo, keys: keys, config: config);

      final libraryId = await setup.create(_passphrase, [loc]);
      const stalePeer = 'dev-old-phone';
      final staleDir = MailboxLayout.deviceDir(
          MailboxLayout.libraryDir('.yinxia-sync', libraryId), stalePeer);
      nas.files['$staleDir/device.yxs'] = Uint8List.fromList([1, 2, 3]);
      nas.files['$staleDir/seg-000000000001-000000000002.yxs'] =
          Uint8List.fromList([4, 5, 6]);
      await repo.touchPeer(
        stalePeer,
        name: '旧手机',
        platform: 'android',
        locations: const ['acct-nas'],
      );
      await repo.hidePeer(stalePeer, true);

      final cleanup = MailboxCleanup(
          repo: repo, setup: setup, locations: _FixedLocations([loc]));
      final report = await cleanup.removePeer(stalePeer);
      expect(report.clean, isTrue);
      expect(report.deleted, 1);
      expect(nas.names(staleDir), isEmpty);
      final peers = await repo.peers();
      expect(peers.where((p) => p.deviceId == stalePeer), isEmpty);
    });

    test('removePeer：已隐藏且 locations 为空的残留设备直接移除本地记录，不碰网盘也不依赖已解锁 libraryId',
        skip: coreLibraryAvailable ? null : kNoCoreLibraryReason, () async {
      final nas = FakeStorageProvider();
      final loc = _loc('acct-nas', nas);
      final fixture = await CoreFixture.open();
      final repo = MailboxRepository(fixture.core);
      final keys = _MemoryKeys();
      final config = AppConfig.forTesting();
      final setup = MailboxSetup(repo: repo, keys: keys, config: config);

      // 刻意不调 setup.create / setKey，模拟启动后同步还没解锁完成（status.libraryId 为空）。
      const orphanPeer = 'dev-orphan-android';
      await repo.touchPeer(
        orphanPeer,
        name: '音匣',
        platform: 'android',
        locations: const [],
      );
      await repo.hidePeer(orphanPeer, true);

      final cleanup = MailboxCleanup(
          repo: repo, setup: setup, locations: _FixedLocations([loc]));
      final report = await cleanup.removePeer(orphanPeer);
      expect(report.clean, isTrue);
      expect(report.deleted, 0);
      expect(
          (await repo.peers()).where((p) => p.deviceId == orphanPeer), isEmpty);
    });
  });
}
