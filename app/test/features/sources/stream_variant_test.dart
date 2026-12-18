// 方案 1 + 方案 2 综合单测：
//   · 纯规则（stream_variant.dart）：筛选无损/高码率、音质策略判定、缓存版本校验；
//   · StreamVariantCatalog & StreamVariantBuilder：增量转码上传、已存在跳过、取消与清理；
//   · 方案 2 单连接边播边缓存（MediaProxy + OfflineCache + TrackResolver）：
//     完整拉流只向远端发起 1 次请求并自动落盘缓存，中途断开不留坏缓存；
//   · 音质策略自动切换（Wi-Fi 原无损 / 流量省流 .m4a / 强制原音质不复用省流缓存）。
import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:yinxia/config/app_config.dart' show StreamQualityMode;
import 'package:yinxia/core/core_client.dart';
import 'package:yinxia/core/ffi/core_methods.dart';
import 'package:yinxia/core/models/track.dart';
import 'package:yinxia/features/library/data/library_repository.dart';
import 'package:yinxia/features/sources/account_repository.dart';
import 'package:yinxia/features/sources/credential_store.dart';
import 'package:yinxia/features/sources/offline_cache.dart';
import 'package:yinxia/features/sources/remote_scanner.dart';
import 'package:yinxia/features/sources/storage_provider.dart';
import 'package:yinxia/features/sources/stream_variant.dart';
import 'package:yinxia/features/sources/stream_variant_builder_io.dart';
import 'package:yinxia/features/sources/track_resolver.dart';

import '../../core_test_util.dart';

Track _fakeTrack({
  String id = 't1',
  String? locator = 'drive-file-1',
  String? format = 'flac',
  String path = 'song.flac',
  int? bitrate = 960,
  int durationMs = 240000,
  int size = 30 * 1024 * 1024,
}) =>
    Track.fromJson({
      'id': id,
      'rootId': 'r1',
      'path': path,
      'title': '测试曲目',
      'artist': '测试歌手',
      'album': '',
      'durationMs': durationMs,
      'bitrate': bitrate,
      'sampleRate': 44100,
      'channels': 2,
      'format': format,
      'size': size,
      'mtime': 1700000000000,
      'addedAt': 1700000000000,
      'rev': 1,
      'updatedAt': 1700000000000,
      'locator': locator,
    });

void main() {
  group('stream_variant 纯规则', () {
    test('无损与超高码率曲目需要生成省流副本，MP3（含 320k）与普通有损跳过', () {
      expect(
          needsStreamVariant(_fakeTrack(format: 'flac', bitrate: 950)), isTrue);
      expect(
          needsStreamVariant(_fakeTrack(format: 'wav', bitrate: null)), isTrue);
      // MP3（即使 320k）不再二次有损转码。
      expect(
          needsStreamVariant(
              _fakeTrack(format: 'mp3', path: 'a.mp3', bitrate: 320)),
          isFalse);
      expect(
          needsStreamVariant(
              _fakeTrack(format: 'mp3', path: 'a.mp3', bitrate: 192)),
          isFalse);
      expect(
          needsStreamVariant(
              _fakeTrack(format: 'm4a', path: 'a.m4a', bitrate: 256)),
          isFalse);
      // .m4a 封装的 ALAC 无损（码率 > 320k）仍需要生成省流副本。
      expect(
          needsStreamVariant(
              _fakeTrack(format: 'm4a', path: 'alac.m4a', bitrate: 920)),
          isTrue);
      // 没有 locator（非云端 Drive 文件）不参与。
      expect(needsStreamVariant(_fakeTrack(locator: null)), isFalse);
    });

    test('shouldUseStreamVariant 按模式和计费网络正确切换', () {
      expect(
          shouldUseStreamVariant(
              mode: StreamQualityMode.auto, isMetered: false),
          isFalse);
      expect(
          shouldUseStreamVariant(mode: StreamQualityMode.auto, isMetered: true),
          isTrue);
      expect(
          shouldUseStreamVariant(
              mode: StreamQualityMode.saver, isMetered: false),
          isTrue);
      expect(
          shouldUseStreamVariant(
              mode: StreamQualityMode.original, isMetered: true),
          isFalse);
    });

    test('强制原音质时不把省流 .m4a 缓存当作无损 FLAC 返回', () {
      final flac = _fakeTrack(format: 'flac', path: 'a.flac');
      expect(
        isCachedFileAcceptableForQuality(
          track: flac,
          cachedFileName: '123.m4a',
          mode: StreamQualityMode.original,
        ),
        isFalse,
      );
      expect(
        isCachedFileAcceptableForQuality(
          track: flac,
          cachedFileName: '123.flac',
          mode: StreamQualityMode.original,
        ),
        isTrue,
      );
      expect(
        isCachedFileAcceptableForQuality(
          track: flac,
          cachedFileName: '123.m4a',
          mode: StreamQualityMode.auto,
        ),
        isTrue,
      );
    });

    test('parseStreamVariantSourceId 正确解析并拒绝非法路径', () {
      expect(parseStreamVariantSourceId('1AbC_2x.m4a'), '1AbC_2x');
      expect(parseStreamVariantSourceId('1AbC_2x.mp3'), isNull);
      expect(parseStreamVariantSourceId('.m4a'), isNull);
      expect(parseStreamVariantSourceId('a/b.m4a'), isNull);
    });
  });

  group('单连接边播边缓存 + 云端省流副本端到端',
      skip: coreLibraryAvailable ? null : kNoCoreLibraryReason, () {
    test('方案 2：完整流播放只发 1 次上游请求，并自动落盘缓存供下次直连本机', () async {
      final fixture = await CoreFixture.open();
      final flacBytes = _fakeFlacBytes(24 * 1024);
      final provider = _FakeGDriveStorage(
        files: {
          'folder1/hi-res.flac': _MemFile(
            id: 'drive-flac-1',
            bytes: flacBytes,
          ),
        },
      );
      final setup = await _setupDriveTrack(
        fixture,
        provider,
        fileName: 'hi-res.flac',
        fileId: 'drive-flac-1',
        bytes: flacBytes,
      );
      final cache = OfflineCache(
        core: fixture.core,
        library: setup.library,
        accounts: setup.accounts,
        dataDir: fixture.dir.path,
        maxBytes: 64 * 1024 * 1024,
        wifiOnly: false,
        isMetered: () async => false,
        resolveProvider: (_) async => provider,
      );
      var cacheChangedCount = 0;
      final cacheCommitted = Completer<void>();
      final resolver = TrackResolver(
        setup.library,
        setup.accounts,
        Future.value(cache),
        autoCacheOnPlay: () => true,
        onCacheChanged: () {
          cacheChangedCount++;
          if (!cacheCommitted.isCompleted) cacheCommitted.complete();
        },
      );
      addTearDown(resolver.close);

      // 首次播放走本机代理，且不预先发起额外后台下载。
      final url = await resolver.resolve(setup.track.id);
      expect(url, startsWith('http://127.0.0.1:'));
      expect(provider.readsOf('drive-flac-1'), 0);

      // 模拟播放器完整拉流。
      final client = HttpClient();
      addTearDown(() => client.close(force: true));
      final req = await client.getUrl(Uri.parse(url!));
      final resp = await req.close();
      final received = await resp.expand((c) => c).toList();
      expect(received, flacBytes);
      await cacheCommitted.future.timeout(const Duration(seconds: 5));

      // 只向远端发起 1 次请求，且自动写入离线缓存。
      expect(provider.readsOf('drive-flac-1'), 1);
      expect(cacheChangedCount, 1);
      final cached = await cache.cachedFile(setup.track);
      expect(cached, isNotNull);
      expect(await cached!.readAsBytes(), flacBytes);

      // 再次解析直接返回本机缓存文件路径，0 流量。
      expect(await resolver.resolve(setup.track.id), cached.path);
      expect(provider.readsOf('drive-flac-1'), 1);
    });

    test('方案 1：增量生成云端省流副本后，移动流量自动切 .m4a 播放，Wi-Fi 仍播原 FLAC', () async {
      final fixture = await CoreFixture.open();
      final flacBytes = _fakeFlacBytes(32 * 1024);
      final aacBytes =
          Uint8List.fromList(List<int>.generate(4096, (i) => i % 251));
      final provider = _FakeGDriveStorage(
        files: {
          'folder1/lossless.flac': _MemFile(
            id: 'drive-flac-2',
            bytes: flacBytes,
          ),
        },
      );
      final setup = await _setupDriveTrack(
        fixture,
        provider,
        fileName: 'lossless.flac',
        fileId: 'drive-flac-2',
        bytes: flacBytes,
      );
      final catalog = StreamVariantCatalog();
      final cache = OfflineCache(
        core: fixture.core,
        library: setup.library,
        accounts: setup.accounts,
        dataDir: fixture.dir.path,
        maxBytes: 64 * 1024 * 1024,
        wifiOnly: false,
        isMetered: () async => false,
        resolveProvider: (_) async => provider,
      );

      // 1. PC 端增量生成省流副本（用假转码器产出 4 KB .m4a）。
      var transcodeCalls = 0;
      final builder = StreamVariantBuilder(
        library: setup.library,
        accounts: setup.accounts,
        catalog: catalog,
        cache: Future.value(cache),
        tempRootDir: fixture.dir.path,
        transcoder: (input, outDir) async {
          transcodeCalls++;
          final out = File('${outDir.path}/encoded.m4a');
          await out.writeAsBytes(aacBytes);
          return out;
        },
      );

      final firstRun =
          await builder.buildForAccount(accountId: setup.accountId);
      expect(firstRun.completed, 1);
      expect(firstRun.failed, 0);
      expect(transcodeCalls, 1);

      // 第二次运行自动增量跳过，不重复转码上传。
      final secondRun =
          await builder.buildForAccount(accountId: setup.accountId);
      expect(secondRun.total, 0);
      expect(secondRun.skipped, 1);
      expect(transcodeCalls, 1);

      final stats = await catalog.stats(
        setup.accountId,
        provider,
        await builder.listDriveTracks(setup.accountId),
        forceRefresh: true,
      );
      expect(stats.eligibleCount, 1);
      expect(stats.builtCount, 1);
      expect(stats.builtBytes, aacBytes.length);

      // 2. 移动网络 + auto 模式：自动走省流 .m4a，不拉原 FLAC！
      var metered = true;
      var quality = StreamQualityMode.auto;
      final resolver = TrackResolver(
        setup.library,
        setup.accounts,
        Future.value(cache),
        variants: catalog,
        qualityMode: () => quality,
        isMetered: () async => metered,
        autoCacheOnPlay: () => false,
      );
      addTearDown(resolver.close);

      final client = HttpClient();
      addTearDown(() => client.close(force: true));

      final saverUrl = await resolver.resolve(setup.track.id);
      final saverResp =
          await (await client.getUrl(Uri.parse(saverUrl!))).close();
      final saverReceived = await saverResp.expand((c) => c).toList();
      expect(saverReceived, aacBytes);

      // 3. 切回 Wi-Fi（metered=false）+ auto 模式：自动播回原版 FLAC！
      metered = false;
      final wifiUrl = await resolver.resolve(setup.track.id);
      final wifiResp = await (await client.getUrl(Uri.parse(wifiUrl!))).close();
      final wifiReceived = await wifiResp.expand((c) => c).toList();
      expect(wifiReceived, flacBytes);

      // 4. Wi-Fi 下手动选 saver 模式：依然走省流 .m4a。
      quality = StreamQualityMode.saver;
      final forceSaverUrl = await resolver.resolve(setup.track.id);
      final forceSaverResp =
          await (await client.getUrl(Uri.parse(forceSaverUrl!))).close();
      expect(await forceSaverResp.expand((c) => c).toList(), aacBytes);

      // 5. 清理云端副本后恢复为 0。
      expect(await catalog.clearAll(setup.accountId, provider), 1);
      final afterClear = await catalog.stats(
        setup.accountId,
        provider,
        await builder.listDriveTracks(setup.accountId),
        forceRefresh: true,
      );
      expect(afterClear.builtCount, 0);
      expect(afterClear.totalCloudFiles, 0);
    });

    test('删除云端原曲后：stats 识别失效副本，空库保护不误删，build/pruneOrphans 精准清理', () async {
      final fixture = await CoreFixture.open();
      final flacBytes = _fakeFlacBytes(20 * 1024);
      final aacBytes =
          Uint8List.fromList(List<int>.generate(2048, (i) => i % 251));
      final provider = _FakeGDriveStorage(
        files: {
          'folder1/keep.flac': _MemFile(id: 'drive-keep', bytes: flacBytes),
        },
      );
      // 预先放入一份「原曲已删除」的孤立省流副本与一份现存曲目的省流副本。
      await provider.writeFile(
        streamVariantAppDataPath('drive-keep'),
        aacBytes,
      );
      await provider.writeFile(
        streamVariantAppDataPath('drive-deleted-song'),
        aacBytes,
      );

      final setup = await _setupDriveTrack(
        fixture,
        provider,
        fileName: 'keep.flac',
        fileId: 'drive-keep',
        bytes: flacBytes,
      );
      final catalog = StreamVariantCatalog();
      final cache = OfflineCache(
        core: fixture.core,
        library: setup.library,
        accounts: setup.accounts,
        dataDir: fixture.dir.path,
        maxBytes: 64 * 1024 * 1024,
        wifiOnly: false,
        isMetered: () async => false,
        resolveProvider: (_) async => provider,
      );
      final builder = StreamVariantBuilder(
        library: setup.library,
        accounts: setup.accounts,
        catalog: catalog,
        cache: Future.value(cache),
        tempRootDir: fixture.dir.path,
        transcoder: (input, outDir) async {
          final out = File('${outDir.path}/encoded.m4a');
          await out.writeAsBytes(aacBytes);
          return out;
        },
      );

      // 1. stats 精准识别 1 首有效 + 1 首失效副本。
      final driveTracks = await builder.listDriveTracks(setup.accountId);
      final stats = await catalog.stats(
        setup.accountId,
        provider,
        driveTracks,
        forceRefresh: true,
      );
      expect(stats.builtCount, 1);
      expect(stats.orphanCount, 1);
      expect(stats.orphanBytes, aacBytes.length);

      // 2. 空库安全保护：传入空 validSourceIds 拒绝删除任何副本。
      final emptyGuard =
          await catalog.pruneOrphans(setup.accountId, provider, const {});
      expect(emptyGuard.deleted, 0);

      // 3. buildForAccount(pruneOrphans: true) 自动清理孤立副本，保留现存歌曲副本。
      final summary = await builder.buildForAccount(
        accountId: setup.accountId,
        pruneOrphans: true,
      );
      expect(summary.total, 0);
      expect(summary.pruned, 1);

      final after = await catalog.stats(
        setup.accountId,
        provider,
        driveTracks,
        forceRefresh: true,
      );
      expect(after.builtCount, 1);
      expect(after.orphanCount, 0);
      expect(after.totalCloudFiles, 1);
      expect(
        await catalog.lookup(setup.accountId, provider, 'drive-keep'),
        isNotNull,
      );
      expect(
        await catalog.lookup(setup.accountId, provider, 'drive-deleted-song'),
        isNull,
      );
    });

    test('未找到 ffmpeg 时前置立即报错，不下载任何远端 FLAC', () async {
      final fixture = await CoreFixture.open();
      final flacBytes = _fakeFlacBytes(16 * 1024);
      final provider = _FakeGDriveStorage(
        files: {
          'folder1/a.flac': _MemFile(id: 'drive-no-ff', bytes: flacBytes),
        },
      );
      final setup = await _setupDriveTrack(
        fixture,
        provider,
        fileName: 'a.flac',
        fileId: 'drive-no-ff',
        bytes: flacBytes,
      );
      final catalog = StreamVariantCatalog();
      final cache = OfflineCache(
        core: fixture.core,
        library: setup.library,
        accounts: setup.accounts,
        dataDir: fixture.dir.path,
        maxBytes: 64 * 1024 * 1024,
        wifiOnly: false,
        isMetered: () async => false,
        resolveProvider: (_) async => provider,
      );
      final builder = StreamVariantBuilder(
        library: setup.library,
        accounts: setup.accounts,
        catalog: catalog,
        cache: Future.value(cache),
        tempRootDir: fixture.dir.path,
        ffmpegPath: () => '${fixture.dir.path}/nonexistent-ffmpeg.exe',
      );

      await expectLater(
        builder.buildForAccount(accountId: setup.accountId),
        throwsA(isA<StateError>()),
      );
      expect(provider.readsOf('drive-no-ff'), 0);
      expect(builder.stateOf(setup.accountId).running, isFalse);
      expect(builder.stateOf(setup.accountId).error, contains('ffmpeg'));
    });

    test('手机端仅 Wi-Fi 保护：移动网络下拒绝下载转码，切回 Wi-Fi 走系统转码器成功上传', () async {
      final fixture = await CoreFixture.open();
      final flacBytes = _fakeFlacBytes(16 * 1024);
      final aacBytes =
          Uint8List.fromList(List<int>.generate(2048, (i) => i % 251));
      final provider = _FakeGDriveStorage(
        files: {
          'folder1/mobile.flac': _MemFile(id: 'drive-mob-1', bytes: flacBytes),
        },
      );
      final setup = await _setupDriveTrack(
        fixture,
        provider,
        fileName: 'mobile.flac',
        fileId: 'drive-mob-1',
        bytes: flacBytes,
      );
      final catalog = StreamVariantCatalog();
      final cache = OfflineCache(
        core: fixture.core,
        library: setup.library,
        accounts: setup.accounts,
        dataDir: fixture.dir.path,
        maxBytes: 64 * 1024 * 1024,
        wifiOnly: true,
        isMetered: () async => false,
        resolveProvider: (_) async => provider,
      );

      var metered = true;
      var nativeEncodeCalls = 0;
      final builder = StreamVariantBuilder(
        library: setup.library,
        accounts: setup.accounts,
        catalog: catalog,
        cache: Future.value(cache),
        tempRootDir: fixture.dir.path,
        isMobileNative: true,
        isMetered: () async => metered,
        wifiOnly: () => true,
        transcoder: (input, outDir) async {
          nativeEncodeCalls++;
          final out = File('${outDir.path}/encoded.m4a');
          await out.writeAsBytes(aacBytes);
          return out;
        },
      );

      // 移动网络下被拦截，0 下载、0 转码。
      await expectLater(
        builder.buildForAccount(accountId: setup.accountId),
        throwsA(isA<StateError>()),
      );
      expect(provider.readsOf('drive-mob-1'), 0);
      expect(nativeEncodeCalls, 0);

      // 连上 Wi-Fi 后直接走系统编码器成功转码并上传。
      metered = false;
      final done = await builder.buildForAccount(accountId: setup.accountId);
      expect(done.completed, 1);
      expect(nativeEncodeCalls, 1);
      expect(
        await catalog.lookup(setup.accountId, provider, 'drive-mob-1'),
        isNotNull,
      );
    });

    test('配置本地同步原目录后：零下载直接从本地硬盘转码上传', () async {
      final fixture = await CoreFixture.open();
      final flacBytes = _fakeFlacBytes(24 * 1024);
      final aacBytes =
          Uint8List.fromList(List<int>.generate(2048, (i) => i % 251));
      final provider = _FakeGDriveStorage(
        files: {
          'folder1/mirror.flac':
              _MemFile(id: 'drive-mirror-1', bytes: flacBytes),
        },
      );
      final setup = await _setupDriveTrack(
        fixture,
        provider,
        fileName: 'mirror.flac',
        fileId: 'drive-mirror-1',
        bytes: flacBytes,
      );

      // 本地硬盘已有同一首歌，但并未加入音匣曲库。
      final localDir = Directory('${fixture.dir.path}/local-sync-music')
        ..createSync(recursive: true);
      final localFile = File('${localDir.path}/mirror.flac')
        ..writeAsBytesSync(flacBytes);

      final catalog = StreamVariantCatalog();
      final cache = OfflineCache(
        core: fixture.core,
        library: setup.library,
        accounts: setup.accounts,
        dataDir: fixture.dir.path,
        maxBytes: 64 * 1024 * 1024,
        wifiOnly: false,
        isMetered: () async => false,
        resolveProvider: (_) async => provider,
      );

      String? encodedInputPath;
      final builder = StreamVariantBuilder(
        library: setup.library,
        accounts: setup.accounts,
        catalog: catalog,
        cache: Future.value(cache),
        tempRootDir: fixture.dir.path,
        localMirrorDir: () => localDir.path,
        transcoder: (input, outDir) async {
          encodedInputPath = input.path;
          final out = File('${outDir.path}/encoded.m4a');
          await out.writeAsBytes(aacBytes);
          return out;
        },
      );

      final summary = await builder.buildForAccount(accountId: setup.accountId);
      expect(summary.completed, 1);
      expect(summary.localHits, 1);
      expect(
        encodedInputPath?.replaceAll('\\', '/'),
        localFile.absolute.path.replaceAll('\\', '/'),
      );
      // 关键断言：0 次从 Google Drive 下载原 FLAC！
      expect(provider.readsOf('drive-mirror-1'), 0);
      expect(
        await catalog.lookup(setup.accountId, provider, 'drive-mirror-1'),
        isNotNull,
      );
    });

    test('TrackResolver.prefetch：后台预缓存下一首，随后播放直接命中本地文件零网络请求', () async {
      final fixture = await CoreFixture.open();
      final flacBytes = _fakeFlacBytes(48 * 1024);
      final provider = _FakeGDriveStorage(files: {
        'folder1/next.flac': _MemFile(id: 'drive-next-1', bytes: flacBytes),
      });
      final setup = await _setupDriveTrack(
        fixture,
        provider,
        fileName: 'next.flac',
        fileId: 'drive-next-1',
        bytes: flacBytes,
      );

      final cache = OfflineCache(
        core: fixture.core,
        library: setup.library,
        accounts: setup.accounts,
        dataDir: fixture.dir.path,
        maxBytes: 100 * 1024 * 1024,
        wifiOnly: false,
        isMetered: () async => false,
      );
      final resolver = TrackResolver(
        setup.library,
        setup.accounts,
        Future.value(cache),
        autoCacheOnPlay: () => true,
        isMetered: () async => false,
      );
      addTearDown(resolver.close);

      // 1. 后台预缓存下一首（只发 1 次上游读取）。
      await resolver.prefetch(setup.track.id);
      expect(provider.readsOf('drive-next-1'), 1);

      // 2. 再次预缓存同一首：已命中本地缓存，0 次上游读取。
      await resolver.prefetch(setup.track.id);
      expect(provider.readsOf('drive-next-1'), 1);

      // 3. 正式切到该曲目播放：直接返回本机缓存文件路径，不再走 HTTP 代理。
      final uri = await resolver.resolve(setup.track.id);
      expect(uri, isNotNull);
      expect(uri!.startsWith('http://'), isFalse);
      expect(File(uri).lengthSync(), flacBytes.length);
      expect(provider.readsOf('drive-next-1'), 1);
    });
  });
}

Future<
    ({
      LibraryRepository library,
      AccountRepository accounts,
      String accountId,
      Track track,
    })> _setupDriveTrack(
  CoreFixture fixture,
  _FakeGDriveStorage provider, {
  required String fileName,
  required String fileId,
  required Uint8List bytes,
}) async {
  final library = LibraryRepository(fixture.core);
  final accounts = _FakeAccountRepository(fixture.core, provider);
  addTearDown(accounts.close);
  await fixture.core.call(CoreMethods.accountUpsert, {
    'kind': 'gdrive',
    'identity': 'user@test.local',
    'displayName': 'Drive',
    'config': const <String, dynamic>{},
  });
  final account = (await accounts.list()).single;
  final added = await fixture.core.call(CoreMethods.libraryAddRoot, {
    'kind': 'gdrive',
    'accountId': account.id,
    'path': 'gdrive://folder/folder1',
    'locator': 'folder1',
    'displayName': 'Drive Music',
  });
  final rootId = added['rootId'] as String;
  final scanner = RemoteScanner(fixture.core, fixture.dir.path);
  final root = (await library.roots()).singleWhere((r) => r.id == rootId);
  await scanner.scan(root, provider);
  final page =
      await library.queryTracks(filter: TrackFilter(rootId: rootId), limit: 10);
  final track = page.items.single;
  expect(track.locator, fileId);
  return (
    library: library,
    accounts: accounts,
    accountId: account.id,
    track: track,
  );
}

class _FakeAccountRepository extends AccountRepository {
  _FakeAccountRepository(CoreClient core, this._provider)
      : super(core, MemoryCredentialStore());

  final StorageProvider _provider;

  @override
  Future<StorageProvider> providerFor(String accountId) async => _provider;
}

Uint8List _fakeFlacBytes(int totalSize) {
  // 极简合法 FLAC 头（fLaC + STREAMINFO 块），确保 RemoteScanner 识别为 flac。
  final out = Uint8List(totalSize);
  out[0] = 0x66; // f
  out[1] = 0x4C; // L
  out[2] = 0x61; // a
  out[3] = 0x43; // C
  out[4] = 0x80; // last metadata block + STREAMINFO (0)
  out[5] = 0x00;
  out[6] = 0x00;
  out[7] = 0x22; // 34 bytes
  // min/max block size
  out[8] = 0x10;
  out[9] = 0x00;
  out[10] = 0x10;
  out[11] = 0x00;
  // sample rate 44100 (0x0AC44) + 2ch + 16bit + ~200s samples
  out[18] = 0x0A;
  out[19] = 0xC4;
  out[20] = 0x42;
  out[21] = 0xF0;
  out[22] = 0x00;
  out[23] = 0x86;
  out[24] = 0x47;
  out[25] = 0x00;
  for (var i = 42; i < totalSize; i++) {
    out[i] = (i * 31) & 0xFF;
  }
  return out;
}

class _MemFile {
  _MemFile({required this.id, required this.bytes});
  final String id;
  final Uint8List bytes;
}

class _FakeGDriveStorage extends StorageProvider {
  _FakeGDriveStorage({required Map<String, _MemFile> files})
      : _files = Map<String, _MemFile>.from(files);

  final Map<String, _MemFile> _files;
  final _readCounts = <String, int>{};
  var _nextId = 1;

  int readsOf(String locator) => _readCounts[locator] ?? 0;

  @override
  String get kind => 'gdrive';

  @override
  StorageCaps get caps => const StorageCaps(
      canWrite: true, rangeRead: true, maxConcurrent: 4, requestsPerSec: 100);

  @override
  Future<void> ensureAuthorized() async {}

  @override
  Future<List<RemoteEntry>> list(String dir, {String? dirLocator}) async {
    final prefix = dir.isEmpty ? '' : '$dir/';
    final out = <RemoteEntry>[];
    for (final e in _files.entries) {
      if (!e.key.startsWith(prefix)) continue;
      final rest = e.key.substring(prefix.length);
      if (rest.contains('/')) continue;
      out.add(RemoteEntry(
        e.key,
        size: e.value.bytes.length,
        mtimeSec: 1700000000,
        locator: e.value.id,
      ));
    }
    return out;
  }

  @override
  Future<RemoteEntry?> stat(String path) async {
    final hit = _files[path];
    if (hit == null) return null;
    return RemoteEntry(
      path,
      size: hit.bytes.length,
      mtimeSec: 1700000000,
      locator: hit.id,
    );
  }

  @override
  Future<void> mkdirs(String dir) async {}

  @override
  Future<RemoteBody> openRead(RemoteEntry file,
      {int? start, int? endInclusive}) async {
    final mem = _files[file.path] ??
        _files.values.where((f) => f.id == file.locator).firstOrNull;
    if (mem == null) {
      throw const StorageException(StorageErrorCode.notFound, 'not found');
    }
    if (start == null && endInclusive == null) {
      _readCounts[mem.id] = (_readCounts[mem.id] ?? 0) + 1;
    }
    final from = start ?? 0;
    final to = endInclusive != null
        ? (endInclusive + 1).clamp(from, mem.bytes.length)
        : mem.bytes.length;
    final slice = Uint8List.sublistView(mem.bytes, from, to);
    return RemoteBody(
      Stream.value(slice),
      contentLength: slice.length,
      totalLength: mem.bytes.length,
    );
  }

  @override
  Future<void> writeFile(String path, Uint8List data) async {
    final existing = _files[path];
    _files[path] = _MemFile(
      id: existing?.id ?? 'appdata-var-${_nextId++}',
      bytes: Uint8List.fromList(data),
    );
  }

  @override
  Future<void> delete(String path) async {
    if (_files.remove(path) == null) {
      throw const StorageException(StorageErrorCode.notFound, 'not found');
    }
  }
}
