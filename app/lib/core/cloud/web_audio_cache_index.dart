// design.md §24.10：静态网页端（GitHub Pages）本地音频缓存的纯 Dart LRU 索引与配额策略。
//
// 不依赖 package:web 也不依赖 dart:io，可在 Dart VM 全量单测：
//   · 管理已缓存 Google Drive 音频的 fileId、字节大小与最近访问时间；
//   · 计算有效上限 = min(用户设定上限, 浏览器可用配额 * 80%)；
//   · 按 LRU 规划待淘汰条目（保护当前正在播放的曲目）；
//   · 序列化到 localStorage，启动时与真实 Cache Storage 键集合对齐。
library;

import 'dart:convert';

import 'package:yinxia/l10n/yx_l10n.dart';

const int kMiB = 1024 * 1024;
const int kGiB = 1024 * 1024 * 1024;

/// 网页设置页提供的音频本地缓存上限档位（0 表示关闭缓存）。
const List<int> kWebAudioCacheLimitPresets = <int>[
  0,
  500 * kMiB,
  1 * kGiB,
  2 * kGiB,
  4 * kGiB,
  8 * kGiB,
  10 * kGiB,
  16 * kGiB,
];

/// 手机浏览器默认音频缓存上限：2 GB。
const int kDefaultMobileWebAudioCacheLimitBytes = 2 * kGiB;

/// PC 桌面浏览器默认音频缓存上限：10 GB。
const int kDefaultDesktopWebAudioCacheLimitBytes = 10 * kGiB;

/// 兜底默认音频缓存上限（未区分设备时按移动端保守值 2 GB）。
const int kDefaultWebAudioCacheLimitBytes =
    kDefaultMobileWebAudioCacheLimitBytes;

/// 按浏览器 User-Agent、Client Hints、触控点数与屏幕短边识别是否为移动端浏览器。
/// 兼容 iPadOS 13+ 默认上报 `Macintosh` 桌面 UA 的场景（`maxTouchPoints > 1`）。
bool isMobileWebClient({
  required String userAgent,
  bool? uaDataMobile,
  int maxTouchPoints = 0,
  int screenMinSide = 0,
}) {
  if (uaDataMobile == true) return true;
  final ua = userAgent.toLowerCase();
  if (ua.contains('iphone') ||
      ua.contains('ipad') ||
      ua.contains('ipod') ||
      ua.contains('android') ||
      ua.contains('mobile') ||
      ua.contains('harmonyos') ||
      ua.contains('windows phone')) {
    return true;
  }
  // iPadOS 13+ Safari 默认伪装为 macOS 桌面 UA，但具备多点触控。
  if (ua.contains('macintosh') && maxTouchPoints > 1) {
    return true;
  }
  if (uaDataMobile == false) return false;
  return maxTouchPoints > 0 && screenMinSide > 0 && screenMinSide < 600;
}

/// 根据设备形态返回默认音频缓存上限：手机 / 平板 2 GB，PC 桌面浏览器 10 GB。
int defaultWebAudioCacheLimitBytes({required bool isMobile}) => isMobile
    ? kDefaultMobileWebAudioCacheLimitBytes
    : kDefaultDesktopWebAudioCacheLimitBytes;

/// 为同步投递箱设备卡片生成可读设备名，便于区分手机网页与电脑网页。
String detectWebDeviceName({
  required String userAgent,
  bool? uaDataMobile,
  int maxTouchPoints = 0,
}) {
  final ua = userAgent.toLowerCase();
  if (ua.contains('iphone')) return yxTr('iPhone 网页');
  if (ua.contains('ipad') || (ua.contains('macintosh') && maxTouchPoints > 1)) {
    return yxTr('iPad 网页');
  }
  if (ua.contains('android')) return yxTr('Android 网页');
  if (uaDataMobile == true || ua.contains('mobile')) return yxTr('手机网页');
  if (ua.contains('windows')) return yxTr('Windows 网页');
  if (ua.contains('macintosh') || ua.contains('mac os')) {
    return yxTr('macOS 网页');
  }
  return yxTr('桌面网页');
}

/// 把字节数格式化成人类可读文本（如 `500 MB`、`2 GB`、`12.4 MB`）。
String formatCacheBytes(int bytes) {
  if (bytes <= 0) return '0 B';
  if (bytes < 1024) return '$bytes B';
  if (bytes < kMiB) return '${(bytes / 1024).toStringAsFixed(1)} KB';
  if (bytes < kGiB) {
    final mb = bytes / kMiB;
    return mb >= 100 || mb == mb.roundToDouble()
        ? '${mb.round()} MB'
        : '${mb.toStringAsFixed(1)} MB';
  }
  final gb = bytes / kGiB;
  return gb == gb.roundToDouble()
      ? '${gb.round()} GB'
      : '${gb.toStringAsFixed(1)} GB';
}

/// 档位按钮展示标签。
String formatCacheLimitLabel(int limitBytes) {
  if (limitBytes <= 0) return yxTr('关闭');
  return formatCacheBytes(limitBytes);
}

class WebAudioCacheEntry {
  const WebAudioCacheEntry({
    required this.fileId,
    required this.sizeBytes,
    required this.lastAccessMs,
    this.mime = '',
  });

  final String fileId;
  final int sizeBytes;
  final int lastAccessMs;
  final String mime;

  WebAudioCacheEntry copyWith({
    int? sizeBytes,
    int? lastAccessMs,
    String? mime,
  }) =>
      WebAudioCacheEntry(
        fileId: fileId,
        sizeBytes: sizeBytes ?? this.sizeBytes,
        lastAccessMs: lastAccessMs ?? this.lastAccessMs,
        mime: mime ?? this.mime,
      );

  Map<String, dynamic> toJson() => {
        'id': fileId,
        'size': sizeBytes,
        'at': lastAccessMs,
        if (mime.isNotEmpty) 'mime': mime,
      };

  static WebAudioCacheEntry? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final id = raw['id'];
    final size = raw['size'];
    final at = raw['at'];
    if (id is! String || id.isEmpty || size is! num || at is! num) return null;
    final mime = raw['mime'];
    return WebAudioCacheEntry(
      fileId: id,
      sizeBytes: size.toInt().clamp(0, 1 << 50),
      lastAccessMs: at.toInt(),
      mime: mime is String ? mime : '',
    );
  }
}

/// 结合用户设定上限与浏览器总配额计算安全有效上限（保留至少 20% 浏览器余量）。
int effectiveWebAudioCacheLimit({
  required int configuredLimitBytes,
  int? browserQuotaBytes,
}) {
  if (configuredLimitBytes <= 0) return 0;
  if (browserQuotaBytes == null || browserQuotaBytes <= 0) {
    return configuredLimitBytes;
  }
  final safeQuota = (browserQuotaBytes * 0.8).floor();
  if (safeQuota <= 0) return 0;
  return configuredLimitBytes < safeQuota ? configuredLimitBytes : safeQuota;
}

class WebAudioCacheIndex {
  WebAudioCacheIndex({DateTime Function()? now}) : _now = now ?? DateTime.now;

  final DateTime Function() _now;
  final Map<String, WebAudioCacheEntry> _entries = {};

  int get count => _entries.length;

  int get totalBytes {
    var sum = 0;
    for (final e in _entries.values) {
      sum += e.sizeBytes;
    }
    return sum;
  }

  Set<String> get fileIds => Set<String>.unmodifiable(_entries.keys);

  bool contains(String fileId) => _entries.containsKey(fileId);

  WebAudioCacheEntry? get(String fileId) => _entries[fileId];

  /// 写入或刷新一首已缓存曲目的大小与最近访问时间。
  void recordCached({
    required String fileId,
    required int sizeBytes,
    String mime = '',
    int? nowMs,
  }) {
    if (fileId.isEmpty || sizeBytes <= 0) return;
    final ts = nowMs ?? _now().millisecondsSinceEpoch;
    final prev = _entries[fileId];
    _entries[fileId] = WebAudioCacheEntry(
      fileId: fileId,
      sizeBytes: sizeBytes,
      lastAccessMs: ts,
      mime: mime.isNotEmpty ? mime : (prev?.mime ?? ''),
    );
  }

  /// 命中本地缓存时更新 LRU 时间戳。
  bool touch(String fileId, {int? nowMs}) {
    final prev = _entries[fileId];
    if (prev == null) return false;
    final ts = nowMs ?? _now().millisecondsSinceEpoch;
    _entries[fileId] = prev.copyWith(lastAccessMs: ts);
    return true;
  }

  bool remove(String fileId) => _entries.remove(fileId) != null;

  void clear() => _entries.clear();

  /// 启动时与真实 Cache Storage 中的文件 id 集合对齐：
  /// 删掉已被浏览器自动驱逐的索引项，并补录索引漏记的已有缓存。
  bool reconcile(Map<String, int> presentFileSizes, {int? nowMs}) {
    var changed = false;
    final toRemove = [
      for (final id in _entries.keys)
        if (!presentFileSizes.containsKey(id)) id,
    ];
    for (final id in toRemove) {
      _entries.remove(id);
      changed = true;
    }
    final ts = nowMs ?? _now().millisecondsSinceEpoch;
    presentFileSizes.forEach((id, size) {
      final prev = _entries[id];
      if (prev == null) {
        _entries[id] = WebAudioCacheEntry(
          fileId: id,
          sizeBytes: size > 0 ? size : 0,
          lastAccessMs: ts,
        );
        changed = true;
      } else if (size > 0 && prev.sizeBytes != size) {
        _entries[id] = prev.copyWith(sizeBytes: size);
        changed = true;
      }
    });
    return changed;
  }

  /// 计算超出有效上限后需要按 LRU 淘汰的 fileId 列表，并从内存索引中移除它们。
  /// [keepFileId]（如当前刚缓存/正在播的曲目）优先保留，除非总容量实在放不下且关闭缓存。
  List<String> evictToLimit({
    required int configuredLimitBytes,
    int? browserQuotaBytes,
    String? keepFileId,
  }) {
    final limit = effectiveWebAudioCacheLimit(
      configuredLimitBytes: configuredLimitBytes,
      browserQuotaBytes: browserQuotaBytes,
    );
    if (limit <= 0) {
      final all = _entries.keys.toList();
      _entries.clear();
      return all;
    }
    var currentTotal = totalBytes;
    if (currentTotal <= limit) return const [];

    final sorted = _entries.values.toList()
      ..sort((a, b) {
        final cmp = a.lastAccessMs.compareTo(b.lastAccessMs);
        if (cmp != 0) return cmp;
        return a.fileId.compareTo(b.fileId);
      });

    final evicted = <String>[];
    for (final entry in sorted) {
      if (currentTotal <= limit) break;
      if (keepFileId != null && entry.fileId == keepFileId) continue;
      _entries.remove(entry.fileId);
      currentTotal -= entry.sizeBytes;
      evicted.add(entry.fileId);
    }
    // 如果剔完所有其他文件后，连单首 keepFileId 自己也大于上限，才连它一并淘汰。
    if (currentTotal > limit &&
        keepFileId != null &&
        _entries.containsKey(keepFileId)) {
      _entries.remove(keepFileId);
      evicted.add(keepFileId);
    }
    return evicted;
  }

  String toJsonString() => jsonEncode({
        'version': 1,
        'entries': [for (final e in _entries.values) e.toJson()],
      });

  void loadJsonString(String? raw) {
    _entries.clear();
    if (raw == null || raw.isEmpty) return;
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return;
      final list = decoded['entries'];
      if (list is! List) return;
      for (final item in list) {
        final entry = WebAudioCacheEntry.fromJson(item);
        if (entry != null) {
          _entries[entry.fileId] = entry;
        }
      }
    } on Object {
      // 索引损坏时清空，等待与 Cache Storage 对齐重建。
      _entries.clear();
    }
  }
}
