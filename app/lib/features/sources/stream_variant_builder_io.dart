// PC 端增量生成云端省流副本（AAC 192k `.m4a`）并上传到 Google Drive `appDataFolder`。
// 仅原生设置页（`settings_page.dart`，位于 dart.library.io 分支）与单测引入，
// 不从 `features/sources/providers.dart` 引入，确保不增加 web_compat_test 基线。
import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/foundation.dart' show ValueNotifier;
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../config/providers.dart' show appConfigProvider;
import '../../core/models/library.dart';
import '../../core/models/track.dart';
import '../../core/models/transcode.dart';
import '../../platform/android_storage.dart'
    show androidStorageProvider, meteredNetworkProvider;
import '../../platform/yx_platform.dart';
import '../library/data/library_repository.dart';
import '../library/providers.dart' show libraryRepositoryProvider;
import '../settings/providers.dart' show appInfoProvider;
import '../transcode/data/transcode_repository.dart';
import '../transcode/providers.dart' show transcodeRepositoryProvider;
import 'account_repository.dart';
import 'offline_cache.dart';
import 'providers.dart'
    show
        accountRepositoryProvider,
        offlineCacheProvider,
        streamVariantCatalogProvider;
import 'storage_provider.dart';
import 'stream_variant.dart';

/// 单首音频转码函数签名（默认走核心 TranscodeRepository，单测可注入假实现）。
typedef SingleTrackTranscoder = Future<File> Function(
  File inputFile,
  Directory outDir,
);

/// 单账号省流副本构建任务的实时状态（存在单实例 Builder 中，切走设置页再切回不丢进度）。
class StreamVariantBuildState {
  const StreamVariantBuildState({
    this.running = false,
    this.cancelling = false,
    this.progress,
    this.error,
  });

  final bool running;
  final bool cancelling;
  final StreamVariantBuildProgress? progress;
  final String? error;
}

/// 一键增量生成云端省流副本服务：
///   · PC 端走 FFmpeg（核心 TranscodeRepository，支持按需在线下载 FFmpeg）；
///   · 手机端（Android / iOS）走系统自带编解码器（MediaCodec / AVFoundation，零安装包增重）。
final streamVariantBuilderProvider =
    FutureProvider<StreamVariantBuilder>((ref) async {
  final info = await ref.watch(appInfoProvider.future);
  final config = ref.watch(appConfigProvider);
  final isMobile = YxPlatform.isAndroid || YxPlatform.isIOS;
  final mobileStorage = isMobile ? ref.read(androidStorageProvider) : null;
  final isMetered = ref.read(meteredNetworkProvider);
  return StreamVariantBuilder(
    library: ref.watch(libraryRepositoryProvider),
    accounts: ref.watch(accountRepositoryProvider),
    catalog: ref.watch(streamVariantCatalogProvider),
    cache: ref.watch(offlineCacheProvider.future),
    tempRootDir: info['dataDir'] as String,
    transcode: isMobile ? null : ref.watch(transcodeRepositoryProvider),
    ffmpegPath: () => config.transcodeFfmpeg,
    localMirrorDir: () => config.cacheStreamVariantLocalDir,
    isMobileNative: isMobile,
    isMetered: isMetered,
    wifiOnly: () => config.downloadWifiOnly,
    transcoder: mobileStorage == null
        ? null
        : (inputFile, outDir) async {
            final outFile = File(
              '${outDir.path}${YxPlatform.pathSeparator}encoded.$kStreamVariantExt',
            );
            await mobileStorage.transcodeToAac(
              inputPath: inputFile.path,
              outputPath: outFile.path,
              bitrate: 192000,
            );
            if (!await outFile.exists() || await outFile.length() == 0) {
              throw StateError('系统转码未生成有效 .$kStreamVariantExt 文件');
            }
            return outFile;
          },
  );
});

class StreamVariantBuilder {
  StreamVariantBuilder({
    required LibraryRepository library,
    required AccountRepository accounts,
    required StreamVariantCatalog catalog,
    required Future<OfflineCache> cache,
    required String tempRootDir,
    TranscodeRepository? transcode,
    String? Function()? ffmpegPath,
    String? Function()? localMirrorDir,
    SingleTrackTranscoder? transcoder,
    bool isMobileNative = false,
    Future<bool> Function()? isMetered,
    bool Function()? wifiOnly,
    int? concurrency,
  })  : _library = library,
        _accounts = accounts,
        _catalog = catalog,
        _cache = cache,
        _tempRootDir = tempRootDir,
        _transcode = transcode,
        _ffmpegPath = ffmpegPath,
        _localMirrorDir = localMirrorDir,
        _transcoder = transcoder,
        _isMobileNative = isMobileNative,
        _isMetered = isMetered ?? (() async => false),
        _wifiOnly = wifiOnly ?? (() => true),
        _concurrency = concurrency ?? (isMobileNative ? 2 : 6);

  final LibraryRepository _library;
  final AccountRepository _accounts;
  final StreamVariantCatalog _catalog;
  final Future<OfflineCache> _cache;
  final String _tempRootDir;
  final TranscodeRepository? _transcode;
  final String? Function()? _ffmpegPath;
  final String? Function()? _localMirrorDir;
  final SingleTrackTranscoder? _transcoder;
  final bool _isMobileNative;
  final Future<bool> Function() _isMetered;
  final bool Function() _wifiOnly;
  final int _concurrency;
  final _activeFutures = <String, Future<StreamVariantBuildProgress>>{};
  final _cancelFlags = <String>{};

  /// 各账号的实时构建状态，供设置页监听（离开设置页再回来仍能看到真实进度和取消按钮）。
  final states = ValueNotifier<Map<String, StreamVariantBuildState>>(const {});

  bool isRunning(String accountId) => _activeFutures.containsKey(accountId);

  StreamVariantBuildState stateOf(String accountId) =>
      states.value[accountId] ?? const StreamVariantBuildState();

  /// 请求取消指定账号正在进行的省流副本生成任务。
  void requestCancel(String accountId) {
    if (!_activeFutures.containsKey(accountId)) return;
    _cancelFlags.add(accountId);
    final cur = stateOf(accountId);
    _setState(
      accountId,
      StreamVariantBuildState(
        running: true,
        cancelling: true,
        progress: cur.progress,
        error: cur.error,
      ),
    );
  }

  void _setState(String accountId, StreamVariantBuildState next) {
    states.value = {...states.value, accountId: next};
  }

  /// 启动前检查本机是否找得到 `ffmpeg`（查找顺序：
  /// 显式设置路径 → `YINXIA_FFMPEG` → 音匣安装目录及 `tools/ffmpeg/` →
  /// `<dataDir>/tools/ffmpeg/` → `PATH`），找不到立刻报错，绝不白下远端 FLAC。
  static String? findFfmpegExecutable({
    String? configuredPath,
    String? dataDir,
  }) {
    final exeName = YxPlatform.isWindows ? 'ffmpeg.exe' : 'ffmpeg';
    final explicit = configuredPath?.trim() ?? '';
    if (explicit.isNotEmpty) {
      return File(explicit).existsSync() ? explicit : null;
    }
    final envPath = YxPlatform.environment['YINXIA_FFMPEG']?.trim() ?? '';
    if (envPath.isNotEmpty) {
      return File(envPath).existsSync() ? envPath : null;
    }
    try {
      final exeDir = File(YxPlatform.resolvedExecutable).parent.path;
      for (final candidatePath in [
        '$exeDir${YxPlatform.pathSeparator}$exeName',
        '$exeDir${YxPlatform.pathSeparator}tools${YxPlatform.pathSeparator}ffmpeg${YxPlatform.pathSeparator}$exeName',
      ]) {
        if (File(candidatePath).existsSync()) return candidatePath;
      }
    } on Object {
      // 忽略异常，继续查数据目录与 PATH。
    }
    if (dataDir != null && dataDir.isNotEmpty) {
      final downloaded =
          '$dataDir${YxPlatform.pathSeparator}tools${YxPlatform.pathSeparator}ffmpeg${YxPlatform.pathSeparator}$exeName';
      if (File(downloaded).existsSync()) return downloaded;
    }
    final pathEnv = YxPlatform.environment['PATH'] ?? '';
    final sep = YxPlatform.isWindows ? ';' : ':';
    for (final rawDir in pathEnv.split(sep)) {
      final dir = rawDir.trim().replaceAll('"', '');
      if (dir.isEmpty) continue;
      final candidate = File('$dir${YxPlatform.pathSeparator}$exeName');
      if (candidate.existsSync()) return candidate.path;
    }
    return null;
  }

  String? _resolveFfmpegForRun() => findFfmpegExecutable(
        configuredPath: _ffmpegPath?.call(),
        dataDir: _tempRootDir,
      );

  Future<void> _ensureEncoderReady() async {
    if (_isMobileNative) {
      if (_wifiOnly() && await _isMetered()) {
        throw StateError('当前为移动网络，请在连接 Wi-Fi 后再生成云端省流副本，以免额外消耗流量。');
      }
      return;
    }
    if (_transcoder != null) return;
    final configured = _ffmpegPath?.call()?.trim() ?? '';
    final resolved = _resolveFfmpegForRun();
    if (resolved != null) return;
    if (configured.isNotEmpty) {
      throw StateError('指定的 ffmpeg 路径不存在：$configured。请检查下方「转码 → ffmpeg 位置」。');
    }
    throw StateError(
      '未找到 ffmpeg，请先点击「一键在线下载 FFmpeg」或在下方「转码 → ffmpeg 位置」中指定 ffmpeg.exe。',
    );
  }

  /// 拉取某账号下全部 Google Drive 曲目（遍历所有已启用的 Drive 音乐源）。
  Future<List<Track>> listDriveTracks(String accountId) async {
    final roots = await _library.roots();
    final driveRootIds = {
      for (final r in roots)
        if (r.enabled && r.kind == 'gdrive' && r.accountId == accountId) r.id,
    };
    if (driveRootIds.isEmpty) return const [];
    final all = <Track>[];
    const pageSize = 500;
    for (final rootId in driveRootIds) {
      var offset = 0;
      while (true) {
        final page = await _library.queryTracks(
          filter: TrackFilter(rootId: rootId),
          limit: pageSize,
          offset: offset,
        );
        if (page.items.isEmpty) break;
        all.addAll(page.items);
        offset += page.items.length;
        if (offset >= page.total) break;
      }
    }
    return all;
  }

  /// 清理该账号下原曲已删除的失效云端省流副本。
  Future<({int deleted, int freedBytes})> pruneOrphansForAccount(
    String accountId,
  ) async {
    final provider = await _accounts.providerFor(accountId);
    await provider.ensureAuthorized();
    final blocked = provider.writeBlocked;
    if (blocked != null) throw blocked;

    final driveTracks = await listDriveTracks(accountId);
    final validIds = {
      for (final t in driveTracks)
        if (t.locator != null && t.locator!.isNotEmpty) t.locator!,
    };
    return _catalog.pruneOrphans(accountId, provider, validIds);
  }

  /// 增量生成并上传省流副本：已存在的自动跳过，本机已有原文件时零下载直接转码；
  /// [pruneOrphans] 为真时，会在确认曲库非空后顺手删除原曲已移除的失效副本。
  /// 若该账号已在运行中，复用同一条任务 Future，绝不返回假的 `total: 0`。
  Future<StreamVariantBuildProgress> buildForAccount({
    required String accountId,
    bool pruneOrphans = true,
    void Function(StreamVariantBuildProgress progress)? onProgress,
    bool Function()? isCancelled,
  }) {
    final running = _activeFutures[accountId];
    if (running != null) return running;

    _cancelFlags.remove(accountId);
    _setState(
      accountId,
      const StreamVariantBuildState(running: true, cancelling: false),
    );
    bool cancelled() =>
        _cancelFlags.contains(accountId) || (isCancelled?.call() ?? false);

    final future = _buildForAccountInternal(
      accountId: accountId,
      pruneOrphans: pruneOrphans,
      onProgress: (p) {
        _setState(
          accountId,
          StreamVariantBuildState(
            running: true,
            cancelling: cancelled(),
            progress: p,
            error: p.lastError,
          ),
        );
        onProgress?.call(p);
      },
      isCancelled: cancelled,
    ).then((summary) {
      _setState(
        accountId,
        StreamVariantBuildState(
          running: false,
          cancelling: false,
          progress: summary,
          error: summary.lastError,
        ),
      );
      return summary;
    }, onError: (Object e, StackTrace st) {
      final cur = stateOf(accountId);
      _setState(
        accountId,
        StreamVariantBuildState(
          running: false,
          cancelling: false,
          progress: cur.progress,
          error: '$e',
        ),
      );
      Error.throwWithStackTrace(e, st);
    });

    _activeFutures[accountId] = future;
    return future.whenComplete(() {
      _activeFutures.remove(accountId);
      _cancelFlags.remove(accountId);
    });
  }

  Future<StreamVariantBuildProgress> _buildForAccountInternal({
    required String accountId,
    required bool pruneOrphans,
    void Function(StreamVariantBuildProgress progress)? onProgress,
    bool Function()? isCancelled,
  }) async {
    // 前置检查：PC 端确保有 ffmpeg，手机端确保遵守仅 Wi-Fi 保护，绝不白下远端 FLAC。
    await _ensureEncoderReady();

    final provider = await _accounts.providerFor(accountId);
    await provider.ensureAuthorized();
    final blocked = provider.writeBlocked;
    if (blocked != null) throw blocked;

    final roots = await _library.roots();
    final rootById = {for (final r in roots) r.id: r};
    final driveTracks = await listDriveTracks(accountId);
    final existing = await _catalog.refresh(accountId, provider);

    final pending = <Track>[];
    final seenLocators = <String>{};
    final validLocators = <String>{};
    var skipped = 0;
    for (final track in driveTracks) {
      final loc = track.locator;
      if (loc != null && loc.isNotEmpty) validLocators.add(loc);
      if (!needsStreamVariant(track)) continue;
      if (!seenLocators.add(loc!)) continue;
      if (existing.containsKey(loc)) {
        skipped++;
      } else {
        pending.add(track);
      }
    }

    var completed = 0;
    var failed = 0;
    var localHits = 0;
    var uploadedBytes = 0;
    var originalBytes = 0;
    var pruned = 0;
    String? lastError;

    StreamVariantBuildProgress snapshot(String title) =>
        StreamVariantBuildProgress(
          total: pending.length,
          completed: completed,
          skipped: skipped,
          failed: failed,
          uploadedBytes: uploadedBytes,
          originalBytes: originalBytes,
          currentTitle: title,
          localHits: localHits,
          pruned: pruned,
          lastError: lastError,
        );

    onProgress?.call(snapshot(''));
    if (pending.isNotEmpty) {
      OfflineCache? offlineCache;
      try {
        offlineCache = await _cache;
      } on Object {
        offlineCache = null;
      }

      // 若用户指定了本机同步原目录，先扫一遍建立相对路径与「文件名+体积」索引，
      // 命中后直接从本地 SSD 转码，彻底省去从 Google Drive 下载 30+ MB FLAC。
      final mirrorPath = _localMirrorDir?.call()?.trim() ?? '';
      final localMirror = mirrorPath.isNotEmpty
          ? await _LocalMirrorIndex.scan(mirrorPath)
          : null;

      final workRoot = Directory('$_tempRootDir/yinxia-stream-build');
      // 清理上次异常退出残留的临时 job 目录，避免占用系统盘空间。
      if (_activeFutures.length <= 1 && await workRoot.exists()) {
        try {
          await workRoot.delete(recursive: true);
        } on Object {
          // 忽略。
        }
      }
      await workRoot.create(recursive: true);

      try {
        var nextIndex = 0;
        Object? fatalError;
        StackTrace? fatalStack;
        final workers = math.max(1, math.min(_concurrency, pending.length));

        Future<void> runWorker() async {
          while (true) {
            if (fatalError != null || (isCancelled?.call() ?? false)) return;
            final idx = nextIndex++;
            if (idx >= pending.length) return;
            final track = pending[idx];
            onProgress?.call(snapshot(track.title));
            final jobDir = await workRoot.createTemp('job-');
            try {
              final resolved = await _resolveSourceFile(
                track: track,
                root: rootById[track.rootId]!,
                roots: roots,
                provider: provider,
                cache: offlineCache,
                localMirror: localMirror,
                jobDir: jobDir,
              );
              if (resolved.fromLocal) localHits++;
              if (fatalError != null || (isCancelled?.call() ?? false)) return;

              final outDir = Directory('${jobDir.path}/out');
              await outDir.create(recursive: true);
              final encoded =
                  await _encodeToAac192(track, resolved.file, outDir);
              if (fatalError != null || (isCancelled?.call() ?? false)) return;

              final bytes = await encoded.readAsBytes();
              await provider.writeFile(
                streamVariantAppDataPath(track.locator!),
                bytes,
              );
              completed++;
              uploadedBytes += bytes.length;
              originalBytes +=
                  track.size > 0 ? track.size : await resolved.file.length();
            } on StorageException catch (e, st) {
              failed++;
              lastError = '${track.title}: ${e.message}';
              // 登录失效或网盘空间不足是全局致命错误，通知所有并发 worker 立刻收手。
              if (e.code == StorageErrorCode.authRequired ||
                  e.code == StorageErrorCode.quota) {
                fatalError ??= e;
                fatalStack ??= st;
                return;
              }
            } on Object catch (e, st) {
              failed++;
              final msg = '$e';
              lastError = '${track.title}: $msg';
              if (msg.contains('ffmpeg') || msg.contains('找不到')) {
                fatalError ??= e;
                fatalStack ??= st;
                return;
              }
            } finally {
              try {
                await jobDir.delete(recursive: true);
              } on Object {
                // 临时目录清理失败不影响后续曲目。
              }
            }
            onProgress?.call(snapshot(track.title));
          }
        }

        await Future.wait([for (var i = 0; i < workers; i++) runWorker()]);
        if (fatalError != null) {
          Error.throwWithStackTrace(fatalError!, fatalStack!);
        }
      } finally {
        try {
          await workRoot.delete(recursive: true);
        } on Object {
          // 忽略。
        }
        _catalog.invalidate(accountId);
      }
    }

    if (pruneOrphans &&
        !(isCancelled?.call() ?? false) &&
        validLocators.isNotEmpty) {
      try {
        final res =
            await _catalog.pruneOrphans(accountId, provider, validLocators);
        pruned = res.deleted;
      } on Object catch (e) {
        lastError ??= '$e';
      }
    }

    final finalSnapshot = snapshot('');
    onProgress?.call(finalSnapshot);
    return finalSnapshot;
  }

  /// 优先复用本机同曲原文件（本地同步目录 → 本地曲库副本 → 原音质离线缓存），
  /// 零下载流量直接转码；本机没有时再从 Google Drive 临时下载到 [jobDir]。
  Future<({File file, bool fromLocal})> _resolveSourceFile({
    required Track track,
    required LibraryRoot root,
    required List<LibraryRoot> roots,
    required StorageProvider provider,
    required OfflineCache? cache,
    required _LocalMirrorIndex? localMirror,
    required Directory jobDir,
  }) async {
    final mirrorHit = localMirror?.lookup(track);
    if (mirrorHit != null) return (file: mirrorHit, fromLocal: true);

    final alternates = await _library.alternates(track.id);
    for (final alt in alternates) {
      final altRoot = roots.where((r) => r.id == alt.rootId).firstOrNull;
      if (altRoot == null || altRoot.isRemote) continue;
      final localPath = absoluteTrackPath(alt, roots);
      final f = File(localPath);
      if (f.existsSync()) return (file: f, fromLocal: true);
    }

    if (cache != null) {
      final cached = await cache.cachedFile(track);
      if (cached != null) {
        final ext = cached.path.split('.').last.toLowerCase();
        if (ext != kStreamVariantExt) return (file: cached, fromLocal: true);
      }
    }

    final base = root.locator ?? '';
    final remotePath = base.isEmpty ? track.path : '$base/${track.path}';
    final remote = track.size > 0
        ? RemoteEntry(
            remotePath,
            size: track.size,
            mtimeSec: track.mtime ~/ 1000,
            locator: track.locator,
          )
        : await provider.stat(remotePath);
    if (remote == null) {
      throw const StorageException(StorageErrorCode.notFound, '远程原文件不存在');
    }

    final ext = normalizedTrackFormat(track);
    final safeExt = ext.isEmpty ? 'audio' : ext;
    final dest = File('${jobDir.path}/source.$safeExt');
    final body = await provider.openRead(remote);
    final sink = dest.openWrite();
    try {
      await for (final chunk in body.stream) {
        sink.add(chunk);
      }
      await sink.flush();
      await sink.close();
    } on Object {
      await sink.close();
      rethrow;
    }
    return (file: dest, fromLocal: false);
  }

  Future<File> _encodeToAac192(
    Track track,
    File inputFile,
    Directory outDir,
  ) async {
    final transcoder = _transcoder;
    if (transcoder != null) {
      return transcoder(inputFile, outDir);
    }
    final resolvedFfmpeg = _resolveFfmpegForRun();
    if (resolvedFfmpeg != null && resolvedFfmpeg.isNotEmpty) {
      // 直接并发拉起 ffmpeg（绕开核心单队列，省掉每首额外 ffprobe 开销，
      // 跳过内嵌大图封面并开启 +faststart 保证云端秒播）。
      final outFile = File(
        '${outDir.path}${YxPlatform.pathSeparator}encoded.$kStreamVariantExt',
      );
      final sr = track.sampleRate ?? 0;
      final args = <String>[
        '-y',
        '-hide_banner',
        '-loglevel',
        'error',
        '-i',
        inputFile.path,
        '-vn',
        '-map',
        '0:a:0',
        '-c:a',
        'aac',
        '-b:a',
        '192k',
        if (sr > 48000) ...['-ar', sr % 44100 == 0 ? '44100' : '48000'],
        '-movflags',
        '+faststart',
        outFile.path,
      ];
      final result = await Process.run(resolvedFfmpeg, args, runInShell: false)
          .timeout(const Duration(minutes: 5));
      if (result.exitCode != 0) {
        final stderr = '${result.stderr}'.trim();
        throw StateError(
          stderr.isNotEmpty ? stderr : 'ffmpeg 转码失败（退出码 ${result.exitCode}）',
        );
      }
      if (!await outFile.exists() || await outFile.length() == 0) {
        throw StateError('转码未生成 .$kStreamVariantExt 输出文件');
      }
      return outFile;
    }

    final repo = _transcode;
    if (repo == null) {
      throw StateError('转码服务未初始化');
    }
    final done = await repo.run(
      TranscodeRequest(
        inputs: [inputFile.path],
        outDir: outDir.path,
        format: TranscodeFormat.aac,
        quality: TranscodeQuality.k192,
        structure: TranscodeStructure.flat,
        overwrite: true,
        jobs: 1,
      ),
      timeout: const Duration(minutes: 10),
    );
    if (!done.allSucceeded) {
      final detail = done.error.isNotEmpty
          ? done.error
          : (done.errors.isNotEmpty ? done.errors.first.message : '转码失败');
      throw StateError(detail);
    }
    await for (final entity in outDir.list(followLinks: false)) {
      if (entity is File &&
          entity.path.toLowerCase().endsWith('.$kStreamVariantExt')) {
        return entity;
      }
    }
    throw StateError('转码未生成 .$kStreamVariantExt 输出文件');
  }
}

/// 本地同步目录快速索引：一次遍历建立「相对路径」与「文件名+精确字节数」两张表，
/// 让 Google Drive 里的每首歌都能 O(1) 命中本地 SSD 上的同一原文件，零下载直转。
class _LocalMirrorIndex {
  _LocalMirrorIndex._(this._byRelPath, this._byNameSize, this._byNameOnly);

  final Map<String, File> _byRelPath;
  final Map<String, File> _byNameSize;
  final Map<String, File?> _byNameOnly;

  static String _normRel(String path) =>
      path.replaceAll('\\', '/').replaceAll(RegExp(r'^/+'), '').toLowerCase();

  static String _baseName(String path) {
    final norm = _normRel(path);
    final slash = norm.lastIndexOf('/');
    return slash >= 0 ? norm.substring(slash + 1) : norm;
  }

  static Future<_LocalMirrorIndex?> scan(String rootDirPath) async {
    final root = Directory(rootDirPath);
    if (!await root.exists()) return null;
    final absRoot = root.absolute.path.replaceAll('\\', '/');
    final prefix = absRoot.endsWith('/') ? absRoot : '$absRoot/';
    final byRel = <String, File>{};
    final byNameSize = <String, File>{};
    final byNameOnly = <String, File?>{};

    try {
      await for (final entity
          in root.list(recursive: true, followLinks: false)) {
        if (entity is! File) continue;
        final full = entity.absolute.path.replaceAll('\\', '/');
        final rel = full.toLowerCase().startsWith(prefix.toLowerCase())
            ? _normRel(full.substring(prefix.length))
            : _baseName(full);
        final base = _baseName(rel);
        byRel[rel] = entity;
        try {
          final size = await entity.length();
          byNameSize['$base|$size'] = entity;
        } on Object {
          // 跳过个别无权限/已消失的文件。
        }
        if (byNameOnly.containsKey(base)) {
          // 同名多文件时标记冲突，避免张冠李戴。
          byNameOnly[base] = null;
        } else {
          byNameOnly[base] = entity;
        }
      }
    } on Object {
      // 目录遍历异常时返回已扫到的部分即可。
    }
    return _LocalMirrorIndex._(byRel, byNameSize, byNameOnly);
  }

  File? lookup(Track track) {
    final rel = _normRel(track.path);
    final exact = _byRelPath[rel];
    if (exact != null && exact.existsSync()) return exact;

    final base = _baseName(rel);
    if (track.size > 0) {
      final sized = _byNameSize['$base|${track.size}'];
      if (sized != null && sized.existsSync()) return sized;
    }
    final unique = _byNameOnly[base];
    if (unique != null && unique.existsSync()) return unique;
    return null;
  }
}
