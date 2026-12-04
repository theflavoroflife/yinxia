// design.md §19.8.3：用真核心索引和内存曲源验证缓存写入及失败回滚。
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:yinxia/core/ffi/core_methods.dart';
import 'package:yinxia/core/models/track.dart';
import 'package:yinxia/features/library/data/library_repository.dart';
import 'package:yinxia/features/sources/account_repository.dart';
import 'package:yinxia/features/sources/credential_store.dart';
import 'package:yinxia/features/sources/offline_cache.dart';
import 'package:yinxia/features/sources/remote_scanner.dart';
import 'package:yinxia/features/sources/storage_provider.dart';
import 'package:yinxia/features/sources/track_resolver.dart';

import '../../core_test_util.dart';

void main() {
  test('离线缓存下载后可复用并登记缓存索引', () async {
    final fixture = await CoreFixture.open();
    final provider = _MemoryStorage(_audioBytes());
    final setup = await _setupRemoteTrack(fixture, provider);
    final cache = _cache(fixture, setup.library, setup.accounts, provider);

    expect(await cache.download(setup.track.id), isTrue);
    final cached = await cache.cachedFile(setup.track);
    expect(cached, isNotNull);
    expect(await cached!.readAsBytes(), provider.bytes);
    expect((await cache.stats()).count, 1);

    expect(await cache.download(setup.track.id), isTrue);
    expect(provider.fullReads, 1);
    await cache.remove(setup.track.id);
    expect(await cache.cachedFile(setup.track), isNull);
    expect((await cache.stats()).count, 0);
  }, skip: coreLibraryAvailable ? null : kNoCoreLibraryReason);

  test('切换缓存目录后重新缓存，原文件和普通下载保留', () async {
    final fixture = await CoreFixture.open();
    final provider = _MemoryStorage(_audioBytes());
    final setup = await _setupRemoteTrack(fixture, provider);
    final original = _cache(fixture, setup.library, setup.accounts, provider);
    expect(await original.download(setup.track.id), isTrue);
    final originalFile = (await original.cachedFile(setup.track))!;

    final parent = Directory(fixture.sub('自选缓存位置'))..createSync();
    final permanent =
        File('${parent.path}/${originalFile.uri.pathSegments.last}')
          ..writeAsStringSync('普通下载');
    final selected = _cache(fixture, setup.library, setup.accounts, provider,
        parentDirectory: parent.path);
    await selected.reconcile();
    expect(selected.directoryPath, OfflineCache.customDirectory(parent.path));
    expect(await selected.cachedFile(setup.track), isNull);
    expect(await originalFile.exists(), isTrue);

    expect(await selected.download(setup.track.id), isTrue);
    final selectedFile = (await selected.cachedFile(setup.track))!;
    expect(selectedFile.parent.path, selected.directoryPath);
    expect(await selectedFile.readAsBytes(), provider.bytes);
    expect(provider.fullReads, 2);
    await selected.remove(setup.track.id);
    expect(await selectedFile.exists(), isFalse);
    expect(await originalFile.exists(), isTrue);
    expect(await permanent.readAsString(), '普通下载');
  }, skip: coreLibraryAvailable ? null : kNoCoreLibraryReason);

  test('远程歌曲自动缓存后下次播放走本机，删除缓存不删除下载目录文件', () async {
    final fixture = await CoreFixture.open();
    final provider = _MemoryStorage(_audioBytes());
    final setup = await _setupRemoteTrack(fixture, provider);
    final target = Directory(fixture.sub('普通下载'))..createSync();
    final permanent = File('${target.path}/保留.txt')..writeAsStringSync('保留');
    await fixture.core
        .call(CoreMethods.downloadConfigure, {'dir': target.path});
    final cache = _cache(fixture, setup.library, setup.accounts, provider);
    final resolver = TrackResolver(
        setup.library, setup.accounts, Future.value(cache),
        autoCacheOnPlay: () => true);
    addTearDown(resolver.close);

    expect(await resolver.resolve(setup.track.id),
        startsWith('http://127.0.0.1:'));
    expect(await cache.download(setup.track.id), isTrue);
    final stored = await cache.cachedFile(setup.track);
    expect(stored, isNotNull);
    expect(stored!.parent.path, cache.directoryPath);
    expect(cache.directoryPath, isNot(startsWith(target.path)));
    expect(await resolver.resolve(setup.track.id), stored.path);
    expect(provider.fullReads, 1);

    await cache.remove(setup.track.id);
    expect(await stored.exists(), isFalse);
    expect(await permanent.readAsString(), '保留');
  }, skip: coreLibraryAvailable ? null : kNoCoreLibraryReason);

  test('远程缓存长度不符时删除临时文件且不登记索引', () async {
    final fixture = await CoreFixture.open();
    final provider = _MemoryStorage(_audioBytes());
    final setup = await _setupRemoteTrack(fixture, provider);
    final cache = _cache(fixture, setup.library, setup.accounts, provider);
    provider.truncateFullRead = true;

    await expectLater(
        cache.download(setup.track.id), throwsA(isA<StorageException>()));
    expect(await cache.list(), isEmpty);
    final directory = Directory('${fixture.dir.path}/cache/audio');
    expect(await directory.list().isEmpty, isTrue);
  }, skip: coreLibraryAvailable ? null : kNoCoreLibraryReason);
}

OfflineCache _cache(CoreFixture fixture, LibraryRepository library,
        AccountRepository accounts, _MemoryStorage provider,
        {String parentDirectory = ''}) =>
    OfflineCache(
      core: fixture.core,
      library: library,
      accounts: accounts,
      dataDir: fixture.dir.path,
      parentDirectory: parentDirectory,
      maxBytes: 1024 * 1024,
      wifiOnly: false,
      isMetered: () async => false,
      resolveProvider: (_) async => provider,
    );

Future<({AccountRepository accounts, LibraryRepository library, Track track})>
    _setupRemoteTrack(CoreFixture fixture, _MemoryStorage provider) async {
  final accounts = AccountRepository(fixture.core, MemoryCredentialStore());
  addTearDown(accounts.close);
  await fixture.core.call(CoreMethods.accountUpsert, {
    'kind': 'webdav',
    'identity': 'https://nas.test/dav/|test',
    'displayName': 'NAS',
    'config': {'baseUrl': 'https://nas.test/dav/'},
  });
  final rootId =
      await accounts.addFolder((await accounts.list()).single, 'music');
  final library = LibraryRepository(fixture.core);
  final root = (await library.roots()).single;
  expect(root.id, rootId);
  await RemoteScanner(fixture.core, fixture.dir.path).scan(root, provider);
  final page =
      await library.queryTracks(filter: TrackFilter(rootId: rootId), limit: 10);
  expect(page.items, hasLength(1));
  return (accounts: accounts, library: library, track: page.items.single);
}

Uint8List _audioBytes() {
  const sampleRate = 8000;
  const frames = sampleRate ~/ 2;
  const dataBytes = frames * 2;
  final out = BytesBuilder();
  void ascii(String value) => out.add(value.codeUnits);
  void le(int value, int count) {
    final data = ByteData(4)..setUint32(0, value, Endian.little);
    out.add(data.buffer.asUint8List(0, count));
  }

  ascii('RIFF');
  le(36 + dataBytes, 4);
  ascii('WAVEfmt ');
  le(16, 4);
  le(1, 2);
  le(1, 2);
  le(sampleRate, 4);
  le(sampleRate * 2, 4);
  le(2, 2);
  le(16, 2);
  ascii('data');
  le(dataBytes, 4);
  out.add(Uint8List(dataBytes));
  return out.takeBytes();
}

class _MemoryStorage extends StorageProvider {
  _MemoryStorage(this.bytes);
  final Uint8List bytes;
  var fullReads = 0;
  var truncateFullRead = false;

  @override
  String get kind => 'webdav';
  @override
  StorageCaps get caps => const StorageCaps(
      canWrite: false, rangeRead: true, maxConcurrent: 2, requestsPerSec: 8);
  @override
  Future<void> ensureAuthorized() async {}
  @override
  Future<List<RemoteEntry>> list(String dir, {String? dirLocator}) async => [
        RemoteEntry('music/song.wav', size: bytes.length, mtimeSec: 42),
      ];
  @override
  Future<RemoteEntry?> stat(String path) async => path == 'music/song.wav'
      ? RemoteEntry(path, size: bytes.length, mtimeSec: 42)
      : null;
  @override
  Future<RemoteBody> openRead(RemoteEntry file,
      {int? start, int? endInclusive}) async {
    final from = start ?? 0;
    final to = (endInclusive ?? bytes.length - 1) + 1;
    var result = bytes.sublist(from, to);
    if (start == null && endInclusive == null) {
      fullReads++;
      if (truncateFullRead) result = result.sublist(0, result.length - 1);
    }
    return RemoteBody(Stream.value(result),
        totalLength:
            start == null && endInclusive == null ? bytes.length : null,
        contentLength: result.length);
  }

  @override
  Future<void> writeFile(String path, Uint8List data) async =>
      throw UnsupportedError('只读');
  @override
  Future<void> delete(String path) async => throw UnsupportedError('只读');
  @override
  Future<void> mkdirs(String dir) async => throw UnsupportedError('只读');
}
