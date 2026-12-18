// 云端省流副本（Google Drive appDataFolder）的纯规则与路径约定：
//   · 存放位置：`appDataFolder/yinxia-stream/v1/<sourceDriveFileId>.m4a`；
//   · 为什么按 Google Drive 源文件 ID（track.locator）命名：
//       PC / Android / iOS / Web 四端即使为同一首歌分配了不同的本地 trackId UUID，
//       只要指向同一份 Google Drive 文件，其 fileId 完全一致——零数据库迁移、
//       单次列目录（pageSize=1000）即可拿到整库省流映射表；
//   · 纯 Dart（不依赖 dart:io / package:web），供原生端与网页端共享。
library;

import 'dart:async';

import '../../config/app_config.dart' show StreamQualityMode;
import '../../core/models/track.dart';
import 'storage_provider.dart';

/// Google Drive `appDataFolder` 下省流副本根目录（带 `appDataFolder/` 前缀，供原生 StorageProvider 使用）。
const kStreamVariantAppDataDir = 'appDataFolder/yinxia-stream/v1';

/// 相对 `appDataFolder` 的路径（供网页端 `DriveWebApi` 使用）。
const kStreamVariantRelativeDir = 'yinxia-stream/v1';

/// 省流副本统一扩展名（AAC 192k 封装为 `.m4a`，全端 Windows/Android/iOS/Chrome/Safari 通吃）。
const kStreamVariantExt = 'm4a';

/// 判定为无损格式的小写扩展名/格式集合。
const kLosslessFormats = <String>{
  'flac',
  'wav',
  'wave',
  'alac',
  'ape',
  'aiff',
  'aif',
  'dsf',
  'dff',
  'wv',
};

/// 明确属于有损编码的小写扩展名/格式集合（含 320k MP3）：
/// 不再二次有损转码成 192k AAC，避免音质代际劣化且浪费云端空间。
/// 注意不把 `m4a` 放进来：`.m4a` 容器既可能是 AAC 也可能是高码率无损 ALAC，
/// 交由下方的码率阈值（> 320 kbps）区分。
const kLossyFormats = <String>{
  'mp3',
  'aac',
  'ogg',
  'opus',
  'wma',
};

/// 根据源文件 ID 拼出省流副本文件名（如 `1AbCdEf.m4a`）。
String streamVariantFileName(String sourceFileId) =>
    '$sourceFileId.$kStreamVariantExt';

/// 根据源文件 ID 拼出在 `GoogleDriveProvider` 中的完整 `appDataFolder` 路径。
String streamVariantAppDataPath(String sourceFileId) =>
    '$kStreamVariantAppDataDir/${streamVariantFileName(sourceFileId)}';

/// 从省流副本文件名反解出源 Google Drive fileId；不合法或扩展名不符返回 null。
String? parseStreamVariantSourceId(String fileName) {
  const suffix = '.$kStreamVariantExt';
  if (!fileName.endsWith(suffix)) return null;
  final id = fileName.substring(0, fileName.length - suffix.length);
  if (id.isEmpty || id.contains('/') || id.contains('\\')) return null;
  return id;
}

/// 标准化音频格式名（小写、去掉前导点）。
String normalizedTrackFormat(Track track) {
  final raw = (track.format ?? '').trim().toLowerCase();
  if (raw.isNotEmpty) return raw.startsWith('.') ? raw.substring(1) : raw;
  final dot = track.path.lastIndexOf('.');
  if (dot < 0 || dot + 1 >= track.path.length) return '';
  return track.path.substring(dot + 1).toLowerCase();
}

/// 这首曲目是否值得生成省流副本（AAC 192k）：
///   · 无损格式（FLAC / WAV / ALAC / APE / AIFF / DSD / WV 等）一律生成；
///   · 明确有损格式（MP3 / AAC / OGG / Opus / WMA，含 320k MP3）一律跳过，
///     避免二次有损压缩劣化音质；
///   · 其余混合容器（如可能封装 ALAC 无损的 `.m4a`）仅在码率 > 320 kbps
///     （或按体积/时长估算 > 320 kbps）时才生成。
bool needsStreamVariant(Track track) {
  final loc = track.locator;
  if (loc == null || loc.isEmpty) return false;
  final fmt = normalizedTrackFormat(track);
  if (kLosslessFormats.contains(fmt)) return true;
  if (kLossyFormats.contains(fmt)) return false;
  final br = track.bitrate;
  if (br != null && br > 320) return true;
  if (br == null && track.durationMs > 10000 && track.size > 0) {
    final estKbps = (track.size * 8) / track.durationMs;
    if (estKbps > 320) return true;
  }
  return false;
}

/// 判断当前播放场景是否应优先使用云端省流副本：
///   · [StreamQualityMode.saver]：始终优先；
///   · [StreamQualityMode.original]：永不使用；
///   · [StreamQualityMode.auto]：仅在移动流量 / 手机省流环境下使用。
bool shouldUseStreamVariant({
  required StreamQualityMode mode,
  required bool isMetered,
}) =>
    switch (mode) {
      StreamQualityMode.saver => true,
      StreamQualityMode.original => false,
      StreamQualityMode.auto => isMetered,
    };

/// 判断已命中的本地缓存文件是否满足当前音质策略：
///   · 当用户明确选择「原音质（original）」且原曲是高码率/无损格式，
///     而本地缓存的文件是省流 `.m4a` 时，不把省流缓存当作原音质直接返回。
bool isCachedFileAcceptableForQuality({
  required Track track,
  required String cachedFileName,
  required StreamQualityMode mode,
}) {
  if (mode != StreamQualityMode.original) return true;
  if (!needsStreamVariant(track)) return true;
  final dot = cachedFileName.lastIndexOf('.');
  if (dot < 0) return true;
  final cachedExt = cachedFileName.substring(dot + 1).toLowerCase();
  final origExt = normalizedTrackFormat(track);
  if (cachedExt == kStreamVariantExt &&
      origExt.isNotEmpty &&
      origExt != kStreamVariantExt) {
    return false;
  }
  return true;
}

/// 估算 192 kbps AAC 转码后的目标体积（字节），用于向用户展示预计节省的流量。
int estimateVariantBytes(Track track) {
  if (track.durationMs > 0) {
    // 192 kbps = 24,000 bytes/sec，加上约 3% 容器/封面开销。
    return ((track.durationMs / 1000.0) * 24720).round();
  }
  return track.size > 0 ? (track.size ~/ 6) : 0;
}

/// 云端省流副本的统计快照（供设置页展示）。
class StreamVariantStats {
  const StreamVariantStats({
    required this.eligibleCount,
    required this.builtCount,
    required this.builtBytes,
    required this.totalOriginalBytes,
    required this.totalCloudFiles,
    this.orphanCount = 0,
    this.orphanBytes = 0,
  });

  final int eligibleCount;
  final int builtCount;
  final int builtBytes;
  final int totalOriginalBytes;
  final int totalCloudFiles;

  /// 原曲已从 Google Drive / 曲库中移除的失效省流副本数量与体积。
  final int orphanCount;
  final int orphanBytes;

  int get pendingCount =>
      eligibleCount > builtCount ? eligibleCount - builtCount : 0;
}

/// 生成过程中的实时进度事件。
class StreamVariantBuildProgress {
  const StreamVariantBuildProgress({
    required this.total,
    required this.completed,
    required this.skipped,
    required this.failed,
    required this.uploadedBytes,
    required this.originalBytes,
    required this.currentTitle,
    this.localHits = 0,
    this.pruned = 0,
    this.lastError,
  });

  final int total;
  final int completed;
  final int skipped;
  final int failed;
  final int uploadedBytes;
  final int originalBytes;
  final String currentTitle;

  /// 直接命中本地原文件零下载直转的曲目数。
  final int localHits;

  /// 本次运行顺手清理掉的失效省流副本数量。
  final int pruned;
  final String? lastError;

  int get processed => completed + skipped + failed;
  int get savedBytes =>
      originalBytes > uploadedBytes ? originalBytes - uploadedBytes : 0;
}

/// 单账号的云端省流副本索引缓存：单次列 `appDataFolder/yinxia-stream/v1` 目录，
/// 之后 10 分钟内播放任意曲目都能 O(1) 零延迟查出是否有对应的 `.m4a` 省流副本。
class StreamVariantCatalog {
  StreamVariantCatalog({
    Duration ttl = const Duration(minutes: 10),
    DateTime Function()? now,
  })  : _ttl = ttl,
        _now = now ?? DateTime.now;

  final Duration _ttl;
  final DateTime Function() _now;
  final _cache =
      <String, ({DateTime fetchedAt, Map<String, RemoteEntry> map})>{};
  final _inFlight = <String, Future<Map<String, RemoteEntry>>>{};

  void invalidate([String? accountId]) {
    if (accountId == null) {
      _cache.clear();
    } else {
      _cache.remove(accountId);
    }
  }

  /// 查询某首 Google Drive 曲目（按源 fileId）是否已有云端省流副本。
  Future<RemoteEntry?> lookup(
    String accountId,
    StorageProvider provider,
    String sourceFileId,
  ) async {
    if (sourceFileId.isEmpty || provider.kind != 'gdrive') return null;
    final map = await _getOrFetch(accountId, provider);
    return map[sourceFileId];
  }

  /// 强制刷新云端省流副本列表。
  Future<Map<String, RemoteEntry>> refresh(
    String accountId,
    StorageProvider provider,
  ) async {
    _cache.remove(accountId);
    return _getOrFetch(accountId, provider);
  }

  Future<Map<String, RemoteEntry>> _getOrFetch(
    String accountId,
    StorageProvider provider,
  ) {
    final existing = _cache[accountId];
    if (existing != null && _now().difference(existing.fetchedAt) < _ttl) {
      return Future.value(existing.map);
    }
    final active = _inFlight[accountId];
    if (active != null) return active;
    final future = _fetch(accountId, provider);
    _inFlight[accountId] = future;
    return future.whenComplete(() => _inFlight.remove(accountId));
  }

  Future<Map<String, RemoteEntry>> _fetch(
    String accountId,
    StorageProvider provider,
  ) async {
    try {
      final entries = await provider.list(kStreamVariantAppDataDir);
      final map = <String, RemoteEntry>{};
      for (final entry in entries) {
        if (entry.isDir) continue;
        final srcId = parseStreamVariantSourceId(entry.name);
        if (srcId == null) continue;
        map[srcId] = entry;
      }
      _cache[accountId] = (fetchedAt: _now(), map: map);
      return map;
    } on StorageException catch (e) {
      if (e.code == StorageErrorCode.notFound) {
        const empty = <String, RemoteEntry>{};
        _cache[accountId] = (fetchedAt: _now(), map: empty);
        return empty;
      }
      rethrow;
    }
  }

  /// 统计该账号下所有 Google Drive 曲目的省流副本覆盖情况。
  Future<StreamVariantStats> stats(
    String accountId,
    StorageProvider provider,
    List<Track> driveTracks, {
    bool forceRefresh = false,
  }) async {
    final map = forceRefresh
        ? await refresh(accountId, provider)
        : await _getOrFetch(accountId, provider);
    var eligibleCount = 0;
    var builtCount = 0;
    var builtBytes = 0;
    var totalOriginalBytes = 0;
    final seen = <String>{};
    final allValidLocators = <String>{};
    for (final track in driveTracks) {
      final loc = track.locator;
      if (loc != null && loc.isNotEmpty) allValidLocators.add(loc);
      if (!needsStreamVariant(track)) continue;
      if (!seen.add(loc!)) continue;
      eligibleCount++;
      totalOriginalBytes += track.size;
      final hit = map[loc];
      if (hit != null) {
        builtCount++;
        builtBytes += hit.size;
      }
    }
    var allCloudBytes = 0;
    var orphanCount = 0;
    var orphanBytes = 0;
    for (final e in map.entries) {
      allCloudBytes += e.value.size;
      // 仅在确认当前已扫描出非空 Drive 曲库时才识别失效/多余副本（原曲已删除或
      // 不再需要省流转码的 MP3 等），防止空库误判。
      if (allValidLocators.isNotEmpty && !seen.contains(e.key)) {
        orphanCount++;
        orphanBytes += e.value.size;
      }
    }
    return StreamVariantStats(
      eligibleCount: eligibleCount,
      builtCount: builtCount,
      builtBytes: allCloudBytes > builtBytes ? allCloudBytes : builtBytes,
      totalOriginalBytes: totalOriginalBytes,
      totalCloudFiles: map.length,
      orphanCount: orphanCount,
      orphanBytes: orphanBytes,
    );
  }

  /// 清理原曲已不在 [validSourceIds] 内的失效云端省流副本。
  /// 安全兜底：[validSourceIds] 为空时不做任何删除，防止曲库尚未扫描时误清空。
  Future<({int deleted, int freedBytes})> pruneOrphans(
    String accountId,
    StorageProvider provider,
    Set<String> validSourceIds,
  ) async {
    if (validSourceIds.isEmpty) return (deleted: 0, freedBytes: 0);
    final map = await refresh(accountId, provider);
    final orphans = [
      for (final e in map.entries)
        if (!validSourceIds.contains(e.key)) e.value,
    ];
    if (orphans.isEmpty) return (deleted: 0, freedBytes: 0);
    var deleted = 0;
    var freedBytes = 0;
    var cursor = 0;
    const concurrency = 4;
    await Future.wait([
      for (var i = 0; i < concurrency; i++)
        () async {
          while (true) {
            final idx = cursor++;
            if (idx >= orphans.length) break;
            final entry = orphans[idx];
            try {
              await provider.delete(entry.path);
              deleted++;
              freedBytes += entry.size;
            } on StorageException catch (e) {
              if (e.code != StorageErrorCode.notFound) rethrow;
            }
          }
        }(),
    ]);
    invalidate(accountId);
    return (deleted: deleted, freedBytes: freedBytes);
  }

  /// 清空该账号下云端 `appDataFolder/yinxia-stream/v1` 中的所有省流副本。
  Future<int> clearAll(
    String accountId,
    StorageProvider provider,
  ) async {
    final map = await refresh(accountId, provider);
    if (map.isEmpty) return 0;
    final entries = map.values.toList();
    var deleted = 0;
    var cursor = 0;
    const concurrency = 4;
    await Future.wait([
      for (var i = 0; i < concurrency; i++)
        () async {
          while (true) {
            final idx = cursor++;
            if (idx >= entries.length) break;
            try {
              await provider.delete(entries[idx].path);
              deleted++;
            } on StorageException catch (e) {
              if (e.code != StorageErrorCode.notFound) rethrow;
            }
          }
        }(),
    ]);
    invalidate(accountId);
    return deleted;
  }
}
