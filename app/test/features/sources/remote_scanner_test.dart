// design.md §19.17：真核心和内存存储源，覆盖探针、增量与中途断线。
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:yinxia/core/ffi/core_methods.dart';
import 'package:yinxia/features/library/data/library_repository.dart';
import 'package:yinxia/features/sources/account_repository.dart';
import 'package:yinxia/features/sources/credential_store.dart';
import 'package:yinxia/features/sources/remote_scanner.dart';
import 'package:yinxia/features/sources/storage_provider.dart';

import '../../core_test_util.dart';

void main() {
  test('Dart 远程扫描只为变化的文件请求探针，目录离线时保留曲目', () async {
    final fixture = await CoreFixture.open();
    final accounts = AccountRepository(fixture.core, MemoryCredentialStore());
    addTearDown(accounts.close);
    await fixture.core.call(CoreMethods.accountUpsert, {
      'kind': 'webdav',
      'identity': 'https://nas.test/dav/|test',
      'displayName': 'NAS',
      'config': {'baseUrl': 'https://nas.test/dav/'},
    });
    final id = await accounts.addFolder((await accounts.list()).single, '我的音乐');
    final library = LibraryRepository(fixture.core);
    final root = (await library.roots()).single;
    expect(root.id, id);
    final scanner = RemoteScanner(fixture.core, fixture.dir.path);
    final store = _ProbeStorage();
    expect((await scanner.scan(root, store))['added'], 1);
    expect(store.reads, 1);
    expect((await scanner.scan(root, store))['skipped'], 1);
    expect(store.reads, 1);
    store.offline = true;
    await expectLater(
        scanner.scan(root, store), throwsA(isA<StorageException>()));
    expect((await library.roots()).single.trackCount, 1);
    expect(await Directory('${fixture.dir.path}/cache/probe').list().isEmpty,
        isTrue);
  }, skip: coreLibraryAvailable ? null : kNoCoreLibraryReason);

  test('远程扫描并发遍历目录与并发解析标签，并通过 onProgress 报告进度', () async {
    final fixture = await CoreFixture.open();
    final accounts = AccountRepository(fixture.core, MemoryCredentialStore());
    addTearDown(accounts.close);
    await fixture.core.call(CoreMethods.accountUpsert, {
      'kind': 'webdav',
      'identity': 'https://nas.test/dav/|pool',
      'displayName': 'NAS',
      'config': {'baseUrl': 'https://nas.test/dav/'},
    });
    final id = await accounts.addFolder((await accounts.list()).single, '我的音乐');
    final library = LibraryRepository(fixture.core);
    final root = (await library.roots()).single;
    expect(root.id, id);

    final scanner = RemoteScanner(fixture.core, fixture.dir.path);
    final store = _ConcurrentStorage();
    final progressEvents = <RemoteScanProgress>[];
    final res = await scanner.scan(
      root,
      store,
      onProgress: progressEvents.add,
    );
    expect(res['added'], 6);
    expect(store.maxInFlightReads, greaterThan(1));
    expect(store.maxInFlightLists, greaterThan(1));
    expect(
        progressEvents.any((p) => p.stage == 'probe' && p.parsed == 6), isTrue);
  }, skip: coreLibraryAvailable ? null : kNoCoreLibraryReason);
}

class _ConcurrentStorage extends StorageProvider {
  int _inFlightReads = 0;
  int maxInFlightReads = 0;
  int _inFlightLists = 0;
  int maxInFlightLists = 0;

  @override
  String get kind => 'webdav';
  @override
  StorageCaps get caps => const StorageCaps(
      canWrite: false, rangeRead: true, maxConcurrent: 4, requestsPerSec: 20);
  @override
  Future<void> ensureAuthorized() async {}

  @override
  Future<List<RemoteEntry>> list(String dir, {String? dirLocator}) async {
    _inFlightLists++;
    if (_inFlightLists > maxInFlightLists) maxInFlightLists = _inFlightLists;
    await Future<void>.delayed(const Duration(milliseconds: 10));
    try {
      if (dir == '我的音乐') {
        return const [
          RemoteEntry('我的音乐/A', size: 0, mtimeSec: 1, isDir: true),
          RemoteEntry('我的音乐/B', size: 0, mtimeSec: 1, isDir: true),
          RemoteEntry('我的音乐/C', size: 0, mtimeSec: 1, isDir: true),
        ];
      }
      return [
        RemoteEntry('$dir/01.mp3', size: 700 * 1024, mtimeSec: 42),
        RemoteEntry('$dir/02.mp3', size: 700 * 1024, mtimeSec: 42),
      ];
    } finally {
      _inFlightLists--;
    }
  }

  @override
  Future<RemoteEntry?> stat(String path) async => null;

  @override
  Future<RemoteBody> openRead(RemoteEntry file,
      {int? start, int? endInclusive}) async {
    _inFlightReads++;
    if (_inFlightReads > maxInFlightReads) maxInFlightReads = _inFlightReads;
    await Future<void>.delayed(const Duration(milliseconds: 10));
    try {
      final length = (endInclusive ?? file.size - 1) - (start ?? 0) + 1;
      return RemoteBody(Stream.value(Uint8List(length)));
    } finally {
      _inFlightReads--;
    }
  }

  @override
  Future<void> writeFile(String path, Uint8List data) =>
      throw UnsupportedError('只读');
  @override
  Future<void> delete(String path) => throw UnsupportedError('只读');
  @override
  Future<void> mkdirs(String dir) => throw UnsupportedError('只读');
}

class _ProbeStorage extends StorageProvider {
  static const _entry = RemoteEntry('我的音乐/歌.mp3', size: 4096, mtimeSec: 42);
  var offline = false;
  var reads = 0;

  @override
  String get kind => 'webdav';
  @override
  StorageCaps get caps => const StorageCaps(
      canWrite: false, rangeRead: true, maxConcurrent: 2, requestsPerSec: 8);
  @override
  Future<void> ensureAuthorized() async {}
  @override
  Future<List<RemoteEntry>> list(String dir, {String? dirLocator}) async {
    if (offline) throw const StorageException(StorageErrorCode.offline, '离线');
    return [_entry];
  }

  @override
  Future<RemoteEntry?> stat(String path) async =>
      path == _entry.path ? _entry : null;
  @override
  Future<RemoteBody> openRead(RemoteEntry file,
      {int? start, int? endInclusive}) async {
    reads++;
    final length = (endInclusive ?? file.size - 1) - (start ?? 0) + 1;
    return RemoteBody(Stream.value(Uint8List(length)));
  }

  @override
  Future<void> writeFile(String path, Uint8List data) =>
      throw UnsupportedError('只读');
  @override
  Future<void> delete(String path) => throw UnsupportedError('只读');
  @override
  Future<void> mkdirs(String dir) => throw UnsupportedError('只读');
}
