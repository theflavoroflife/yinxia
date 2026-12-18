// design.md §24.10：浏览器 Cache Storage 本地音频持久化缓存管理器。
//
// 只有 web_main.dart 导入它（依赖 package:web）；LRU 索引与配额算法在纯 Dart
// `web_audio_cache_index.dart` 中，已在 Dart VM 单测覆盖。
import 'dart:async';
import 'dart:js_interop';
import 'dart:js_interop_unsafe';
import 'dart:typed_data';

import 'package:web/web.dart';

import 'browser_google_auth.dart';
import 'web_audio_cache_index.dart';

const _kAudioCacheName = 'yinxia-drive-audio-v1';
const _kCacheKeyPrefix = 'https://yinxia.cache/drive-audio/';

class BrowserAudioCacheStats {
  const BrowserAudioCacheStats({
    required this.limitBytes,
    required this.cachedCount,
    required this.cachedBytes,
    this.browserQuotaBytes,
  });

  final int limitBytes;
  final int cachedCount;
  final int cachedBytes;
  final int? browserQuotaBytes;
}

class BrowserAudioCache {
  BrowserAudioCache({
    required BrowserCloudStorage storage,
    required BrowserGoogleAuth auth,
    required void Function(BrowserAudioCacheStats stats) onStatsChanged,
    int defaultLimitBytes = kDefaultWebAudioCacheLimitBytes,
  })  : _storage = storage,
        _auth = auth,
        _onStatsChanged = onStatsChanged {
    _limitBytes = _storage.savedAudioCacheLimitBytes ?? defaultLimitBytes;
    _index.loadJsonString(_storage.savedAudioCacheIndex);
  }

  final BrowserCloudStorage _storage;
  final BrowserGoogleAuth _auth;
  final void Function(BrowserAudioCacheStats stats) _onStatsChanged;
  final WebAudioCacheIndex _index = WebAudioCacheIndex();

  late int _limitBytes;
  int? _browserQuotaBytes;
  bool _persistRequested = false;
  bool _listenerAttached = false;
  String? _lastBlobUrl;

  int get limitBytes => _limitBytes;
  int get cachedCount => _index.count;
  int get cachedBytes => _index.totalBytes;
  int? get browserQuotaBytes => _browserQuotaBytes;

  BrowserAudioCacheStats get stats => BrowserAudioCacheStats(
        limitBytes: _limitBytes,
        cachedCount: _index.count,
        cachedBytes: _index.totalBytes,
        browserQuotaBytes: _browserQuotaBytes,
      );

  int get effectiveLimitBytes => effectiveWebAudioCacheLimit(
        configuredLimitBytes: _limitBytes,
        browserQuotaBytes: _browserQuotaBytes,
      );

  static String _cacheKeyFor(String fileId) =>
      '$_kCacheKeyPrefix${Uri.encodeComponent(fileId)}';

  static String? _fileIdFromKey(String url) {
    if (!url.startsWith(_kCacheKeyPrefix)) return null;
    final encoded = url.substring(_kCacheKeyPrefix.length);
    if (encoded.isEmpty) return null;
    try {
      return Uri.decodeComponent(encoded);
    } on Object {
      return encoded;
    }
  }

  final Map<String, ({int status, String detail, int atMs})> _recentSwErrors =
      {};

  /// 消费最近 15 秒内 Service Worker 为该 fileId 上报的上游 HTTP 错误，
  /// 让播放失败回退层能够区分「令牌过期 401」「频控 403」「文件缺失 404」「网络 502」，
  /// 而不是被浏览器一律误报成「不支持这个格式」。
  ({int status, String detail})? consumeRecentSwError(String fileId) {
    final entry = _recentSwErrors.remove(fileId);
    if (entry == null) return null;
    final ageMs = DateTime.now().millisecondsSinceEpoch - entry.atMs;
    if (ageMs > 15000) return null;
    return (status: entry.status, detail: entry.detail);
  }

  /// 初始化：挂 SW 缓存消息监听、查询浏览器可用配额、与真实 Cache Storage 对齐、
  /// 并把缓存上限同步给 SW。全部容错，永不阻断应用启动。
  Future<void> init() async {
    _attachSwListener();
    _emitStats();
    await _refreshBrowserQuota();
    await _reconcileWithCacheStorage();
    await _evictIfNeeded();
    await syncConfigToSw();
    _emitStats();
  }

  /// 把当前缓存开关与有效单文件上限发给 Service Worker。
  Future<void> syncConfigToSw() async {
    final eff = effectiveLimitBytes;
    await _auth.pushCacheConfigToSw(
      enabled: eff > 0,
      maxFileBytes: eff,
    );
  }

  bool _reconciled = false;

  /// 快速同步检查内存索引：已完成启动对齐且未在索引里时可直接免查 Cache Storage，
  /// 尽量保留 iOS Safari 的用户点击手势激活窗口。
  bool mayHaveCached(String fileId) => !_reconciled || _index.contains(fileId);

  /// 检查某首 Google Drive 歌曲是否已缓存在当前浏览器 Cache Storage 中。
  Future<bool> hasCachedFile(String fileId) async {
    if (fileId.isEmpty) return false;
    if (_reconciled && !_index.contains(fileId)) return false;
    final cache = await _openCache();
    if (cache == null) return false;
    try {
      final matched = await cache.match(_cacheKeyFor(fileId).toJS).toDart;
      final hit = matched != null;
      if (!hit && _index.remove(fileId)) {
        _persistIndex();
        _emitStats();
      }
      return hit;
    } on Object {
      return false;
    }
  }

  /// 无 SW 接管时直接从 Cache Storage 读出 Blob URL（零网络、免登录播放）。
  Future<String?> readCachedBlobUrl(String fileId) async {
    final cache = await _openCache();
    if (cache == null) return null;
    try {
      final resp = await cache.match(_cacheKeyFor(fileId).toJS).toDart;
      if (resp == null) return null;
      final blob = await resp.blob().toDart;
      _revokeLastBlob();
      final url = URL.createObjectURL(blob);
      _lastBlobUrl = url;
      if (_index.touch(fileId)) {
        _persistIndex();
      } else {
        _index.recordCached(
          fileId: fileId,
          sizeBytes: blob.size,
          mime: blob.type,
        );
        _persistIndex();
        _emitStats();
      }
      return url;
    } on Object {
      return null;
    }
  }

  /// 无 SW 降级路径下，下载完音频字节后顺手写入 Cache Storage 并执行 LRU 淘汰。
  Future<void> putBytes(String fileId, Uint8List bytes, String mime) async {
    final eff = effectiveLimitBytes;
    if (eff <= 0 || bytes.isEmpty || bytes.length > eff) return;
    final cache = await _openCache();
    if (cache == null) return;
    try {
      _maybeRequestPersistentStorage();
      final copy = Uint8List.fromList(bytes);
      final blob = Blob(
        <JSAny>[copy.toJS].toJS,
        BlobPropertyBag(type: mime.isEmpty ? 'application/octet-stream' : mime),
      );
      final headers = Headers();
      headers.set(
          'Content-Type', mime.isEmpty ? 'application/octet-stream' : mime);
      headers.set('Content-Length', '${bytes.length}');
      headers.set('Accept-Ranges', 'bytes');
      final response = Response(
        blob,
        ResponseInit(status: 200, statusText: 'OK', headers: headers),
      );
      await cache.put(_cacheKeyFor(fileId).toJS, response).toDart;
      _index.recordCached(fileId: fileId, sizeBytes: bytes.length, mime: mime);
      await _evictIfNeeded(keepFileId: fileId);
      _persistIndex();
      _emitStats();
    } on Object catch (e) {
      console.warn('[Yinxia Cache] putBytes failed: $e'.toJS);
    }
  }

  /// 修改本地音频缓存上限（字节；0 表示关闭并清空已缓存音频）。
  Future<void> setLimitBytes(int limitBytes) async {
    _limitBytes = limitBytes < 0 ? 0 : limitBytes;
    _storage.savedAudioCacheLimitBytes = _limitBytes;
    await _refreshBrowserQuota();
    if (_limitBytes <= 0) {
      await clearAll();
    } else {
      await _evictIfNeeded();
      _persistIndex();
      _emitStats();
    }
    await syncConfigToSw();
  }

  /// 清空所有浏览器本地缓存音频并重置索引。
  Future<void> clearAll() async {
    _revokeLastBlob();
    try {
      await window.caches.delete(_kAudioCacheName).toDart;
    } on Object {
      // ignore
    }
    _index.clear();
    _persistIndex();
    _emitStats();
  }

  void _attachSwListener() {
    if (_listenerAttached) return;
    _listenerAttached = true;
    try {
      final swContainer = window.navigator.serviceWorker;
      swContainer.addEventListener(
        'message',
        ((MessageEvent event) {
          final raw = event.data;
          if (raw == null || !raw.typeofEquals('object')) return;
          final obj = raw as JSObject;
          final type = _jsString(obj, 'type');
          final fileId = _jsString(obj, 'fileId');
          if (fileId.isEmpty) return;
          if (type == 'audioCached') {
            final size = _jsInt(obj, 'size');
            final mime = _jsString(obj, 'mime');
            _maybeRequestPersistentStorage();
            _index.recordCached(fileId: fileId, sizeBytes: size, mime: mime);
            unawaited(() async {
              await _evictIfNeeded(keepFileId: fileId);
              _persistIndex();
              _emitStats();
            }());
          } else if (type == 'audioCacheHit') {
            if (_index.touch(fileId)) {
              _persistIndex();
            }
          } else if (type == 'audioError') {
            final status = _jsInt(obj, 'status');
            final detail = _jsString(obj, 'detail');
            if (status > 0) {
              _recentSwErrors[fileId] = (
                status: status,
                detail: detail,
                atMs: DateTime.now().millisecondsSinceEpoch,
              );
            }
          }
        }).toJS,
      );
    } on Object {
      // ignore
    }
  }

  Future<Cache?> _openCache() async {
    try {
      return await window.caches.open(_kAudioCacheName).toDart;
    } on Object {
      return null;
    }
  }

  Future<void> _reconcileWithCacheStorage() async {
    final cache = await _openCache();
    if (cache == null) return;
    try {
      final keys = (await cache.keys().toDart).toDart;
      final present = <String, int>{};
      for (final req in keys) {
        final fileId = _fileIdFromKey(req.url);
        if (fileId == null) continue;
        var size = _index.get(fileId)?.sizeBytes ?? 0;
        if (size <= 0) {
          final resp = await cache.match(req).toDart;
          final cl = resp?.headers.get('content-length');
          size = int.tryParse(cl ?? '') ?? 0;
        }
        present[fileId] = size;
      }
      if (_index.reconcile(present)) {
        _persistIndex();
      }
      _reconciled = true;
    } on Object {
      // ignore
    }
  }

  Future<void> _evictIfNeeded({String? keepFileId}) async {
    final toDelete = _index.evictToLimit(
      configuredLimitBytes: _limitBytes,
      browserQuotaBytes: _browserQuotaBytes,
      keepFileId: keepFileId,
    );
    if (toDelete.isEmpty) return;
    final cache = await _openCache();
    if (cache != null) {
      for (final id in toDelete) {
        try {
          await cache.delete(_cacheKeyFor(id).toJS).toDart;
        } on Object {
          // ignore
        }
      }
    }
    console.log(
        '[Yinxia Cache] evicted ${toDelete.length} tracks to stay within ${formatCacheBytes(effectiveLimitBytes)}'
            .toJS);
  }

  Future<void> _refreshBrowserQuota() async {
    try {
      final nav = window.navigator as JSObject;
      if (!nav.hasProperty('storage'.toJS).toDart) return;
      final storageObj = nav.getProperty<JSAny?>('storage'.toJS) as JSObject?;
      if (storageObj == null ||
          !storageObj.hasProperty('estimate'.toJS).toDart) {
        return;
      }
      final est = (await storageObj
          .callMethod<JSPromise<JSAny?>>('estimate'.toJS)
          .toDart) as JSObject?;
      if (est == null) return;
      final quota = _jsInt(est, 'quota');
      if (quota > 0) {
        _browserQuotaBytes = quota;
      }
    } on Object {
      // ignore
    }
  }

  void _maybeRequestPersistentStorage() {
    if (_persistRequested) return;
    _persistRequested = true;
    try {
      final nav = window.navigator as JSObject;
      if (!nav.hasProperty('storage'.toJS).toDart) return;
      final storageObj = nav.getProperty<JSAny?>('storage'.toJS) as JSObject?;
      if (storageObj == null ||
          !storageObj.hasProperty('persist'.toJS).toDart) {
        return;
      }
      unawaited(
        storageObj
            .callMethod<JSPromise<JSAny?>>('persist'.toJS)
            .toDart
            .then<void>((_) {}, onError: (Object _) {}),
      );
    } on Object {
      // ignore
    }
  }

  void _persistIndex() {
    _storage.savedAudioCacheIndex = _index.toJsonString();
  }

  void _emitStats() => _onStatsChanged(stats);

  void _revokeLastBlob() {
    final old = _lastBlobUrl;
    if (old != null) {
      try {
        URL.revokeObjectURL(old);
      } on Object {
        // ignore
      }
      _lastBlobUrl = null;
    }
  }

  static String _jsString(JSObject obj, String key) {
    final v = obj.getProperty<JSAny?>(key.toJS);
    if (v == null || v.isUndefinedOrNull) return '';
    return (v as JSString).toDart;
  }

  static int _jsInt(JSObject obj, String key) {
    final v = obj.getProperty<JSAny?>(key.toJS);
    if (v == null || v.isUndefinedOrNull) return 0;
    return (v as JSNumber).toDartDouble.round();
  }
}
