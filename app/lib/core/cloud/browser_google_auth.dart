// design.md §24.3 / §24.4 / §24.8：浏览器侧的 Google 授权（支持 Cloudflare Worker
// 长期自动续期与纯前端 GIS 两种模式）、drive_audio_sw.js 音频流式代理注册、
// Blob URL 兜底与 localStorage 状态持久化。
// 只有 web_main.dart 导入它（依赖 package:web）。
import 'dart:async';
import 'dart:convert';
import 'dart:js_interop';
import 'dart:js_interop_unsafe';
import 'dart:math';
import 'dart:typed_data';

import 'package:web/web.dart' hide WebTransport;
import 'package:yinxia/l10n/yx_l10n.dart';

import 'cloud_mode.dart';
import 'drive_web_api.dart';

const _kCloudScopes = 'https://www.googleapis.com/auth/drive.readonly '
    'https://www.googleapis.com/auth/drive.appdata';

const _kKeyMode = 'yinxia.cloud.mode';
const _kKeyClientId = 'yinxia.cloud.clientId';
const _kKeyWorkerUrl = 'yinxia.cloud.workerUrl';
const _kKeyDeviceId = 'yinxia.cloud.deviceId';
const _kKeyLibraryId = 'yinxia.cloud.libraryId';
const _kKeySyncKey = 'yinxia.cloud.syncKey';
const _kKeyAccessToken = 'yinxia.cloud.accessToken';
const _kKeyAccessTokenExp = 'yinxia.cloud.accessTokenExp';
const _kKeyRefreshTicket = 'yinxia.cloud.refreshTicket';
const _kKeyOAuthState = 'yinxia.cloud.oauthState';
const _kKeyLibraryJson = 'yinxia.cloud.libraryJson';
const _kKeyFolderCache = 'yinxia.cloud.folderCache';
const _kKeyStoreCache = 'yinxia.cloud.storeCache';
const _kKeyAudioCacheLimit = 'yinxia.cloud.audioCacheLimit';
const _kKeyAudioCacheIndex = 'yinxia.cloud.audioCacheIndex';

/// 浏览器 localStorage 里保存的云端模式状态。
/// - 缓存的 `access_token`（1 小时有效）让刷新页面时无需重登；
/// - 若配置了 Cloudflare Worker，还会存 Worker 用 AES-256-GCM 封装后的不透明
///   `refreshTicket`（前端无法解出 Google refresh_token 或 client_secret），实现
///   跨天 / 跨重启的静默续期。
class BrowserCloudStorage {
  const BrowserCloudStorage();

  String? _read(String key) {
    try {
      return window.localStorage.getItem(key);
    } on Object {
      return null;
    }
  }

  void _write(String key, String? value) {
    try {
      if (value == null || value.isEmpty) {
        window.localStorage.removeItem(key);
      } else {
        window.localStorage.setItem(key, value);
      }
    } on Object {
      // 浏览器禁用站点存储时退回纯内存，不报错。
    }
  }

  String? _readSession(String key) {
    try {
      final v = window.sessionStorage.getItem(key);
      if (v != null && v.isNotEmpty) return v;
    } on Object {
      // ignore
    }
    return _read(key);
  }

  void _writeSession(String key, String? value) {
    try {
      if (value == null || value.isEmpty) {
        window.sessionStorage.removeItem(key);
      } else {
        window.sessionStorage.setItem(key, value);
      }
    } on Object {
      // ignore
    }
    _write(key, value);
  }

  String? get savedMode => _read(_kKeyMode);
  set savedMode(String? v) => _write(_kKeyMode, v);

  String? get savedClientId => _read(_kKeyClientId);
  set savedClientId(String? v) => _write(_kKeyClientId, v);

  String? get savedWorkerUrl => _read(_kKeyWorkerUrl);
  set savedWorkerUrl(String? v) => _write(_kKeyWorkerUrl, v);

  String? get savedRefreshTicket => _read(_kKeyRefreshTicket);
  set savedRefreshTicket(String? v) => _write(_kKeyRefreshTicket, v);

  String? get pendingOAuthState => _readSession(_kKeyOAuthState);
  set pendingOAuthState(String? v) => _writeSession(_kKeyOAuthState, v);

  /// 缓存已验证过的 `library.json` 文本（同步库一旦创建就不可变），刷新时省去 4 轮
  /// 串行 Drive 请求。
  String? get savedLibraryJson => _read(_kKeyLibraryJson);
  set savedLibraryJson(String? v) => _write(_kKeyLibraryJson, v);

  /// 缓存 `appDataFolder` 目录 id 映射，刷新时直接列 `devices` 目录，省去逐层查找。
  Map<String, String> readFolderCache() {
    final raw = _read(_kKeyFolderCache);
    if (raw == null || raw.isEmpty) return const {};
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return const {};
      final out = <String, String>{};
      decoded.forEach((k, v) {
        if (k is String && v is String && k.isNotEmpty && v.isNotEmpty) {
          out[k] = v;
        }
      });
      return out;
    } on Object {
      return const {};
    }
  }

  void saveFolderCache(Map<String, String> cache) {
    if (cache.isEmpty) {
      _write(_kKeyFolderCache, null);
    } else {
      _write(_kKeyFolderCache, jsonEncode(cache));
    }
  }

  /// 缓存已解密的曲库与投递箱快照，刷新或再次登录时秒进曲库、后台增量同步。
  String? get savedStoreCache => _read(_kKeyStoreCache);
  set savedStoreCache(String? v) => _write(_kKeyStoreCache, v);

  /// 用户设定的浏览器本地音频缓存上限（字节），null 表示未自定义（走默认 2 GB）。
  int? get savedAudioCacheLimitBytes {
    final raw = _read(_kKeyAudioCacheLimit);
    if (raw == null || raw.isEmpty) return null;
    return int.tryParse(raw);
  }

  set savedAudioCacheLimitBytes(int? v) =>
      _write(_kKeyAudioCacheLimit, v == null ? null : '$v');

  /// 浏览器本地音频缓存的 LRU 索引 JSON。
  String? get savedAudioCacheIndex => _read(_kKeyAudioCacheIndex);
  set savedAudioCacheIndex(String? v) => _write(_kKeyAudioCacheIndex, v);

  void clearLibraryCache() {
    _write(_kKeyLibraryJson, null);
    _write(_kKeyFolderCache, null);
    _write(_kKeyStoreCache, null);
  }

  ({String token, int expiresAtMs})? readCachedToken() {
    final tok = _read(_kKeyAccessToken);
    final expRaw = _read(_kKeyAccessTokenExp);
    if (tok == null || tok.isEmpty || expRaw == null) return null;
    final exp = int.tryParse(expRaw);
    if (exp == null || exp <= 0) return null;
    return (token: tok, expiresAtMs: exp);
  }

  void saveCachedToken({required String token, required int expiresAtMs}) {
    _write(_kKeyAccessToken, token);
    _write(_kKeyAccessTokenExp, '$expiresAtMs');
  }

  void clearCachedToken() {
    _write(_kKeyAccessToken, null);
    _write(_kKeyAccessTokenExp, null);
  }

  /// 这台浏览器在同步投递箱里的持久设备 id（避免每次刷新都建一个新设备目录）。
  String getOrCreateDeviceId() {
    final existing = _read(_kKeyDeviceId);
    if (existing != null && existing.isNotEmpty) return existing;
    final rand = Random();
    final ms = DateTime.now()
        .millisecondsSinceEpoch
        .toRadixString(16)
        .padLeft(12, '0');
    final buf = StringBuffer('web-$ms-');
    for (var i = 0; i < 12; i++) {
      buf.write(rand.nextInt(16).toRadixString(16));
    }
    final id = buf.toString();
    _write(_kKeyDeviceId, id);
    return id;
  }

  ({String libraryId, Uint8List key})? readSavedSyncKey() {
    final libId = _read(_kKeyLibraryId);
    final keyB64 = _read(_kKeySyncKey);
    if (libId == null || libId.isEmpty || keyB64 == null || keyB64.isEmpty) {
      return null;
    }
    try {
      final bytes = base64Decode(keyB64);
      if (bytes.length != 32) return null;
      return (libraryId: libId, key: bytes);
    } on Object {
      return null;
    }
  }

  void saveSyncKey({required String libraryId, required Uint8List key}) {
    _write(_kKeyLibraryId, libraryId);
    _write(_kKeySyncKey, base64Encode(key));
  }

  void clearSyncKey() {
    _write(_kKeyLibraryId, null);
    _write(_kKeySyncKey, null);
  }
}

/// Google 授权 + Cloudflare Worker 静默续期 + Service Worker 音频流式代理管理。
class BrowserGoogleAuth {
  BrowserGoogleAuth({
    required String clientId,
    String workerUrl = '',
    BrowserCloudStorage storage = const BrowserCloudStorage(),
  })  : _clientId = clientId.trim(),
        _workerUrl = workerUrl.trim(),
        _storage = storage {
    final cached = _storage.readCachedToken();
    if (cached != null) {
      _accessToken = cached.token;
      _expiresAtMs = cached.expiresAtMs;
    }
    _refreshTicket = _storage.savedRefreshTicket;
    _installVisibilityRefresh();
    _scheduleProactiveRefresh();
  }

  final BrowserCloudStorage _storage;
  String _clientId;
  String _workerUrl;
  String? _accessToken;
  int _expiresAtMs = 0;
  String? _refreshTicket;
  Future<String>? _refreshInFlight;
  bool? _workerReachable;
  String? _probedWorkerUrl;
  int _probedAtMs = 0;
  Future<bool>? _workerProbeInFlight;
  Timer? _proactiveRefreshTimer;
  bool _swReady = false;
  String? _swScope;
  String? _lastPushedToken;
  Future<bool>? _swInit;
  String? _lastBlobUrl;

  String get clientId => _clientId;
  set clientId(String value) => _clientId = value.trim();

  String get workerUrl => _workerUrl;
  set workerUrl(String value) {
    final next = value.trim();
    if (next == _workerUrl) return;
    _workerUrl = next;
    _workerReachable = null;
    _probedWorkerUrl = null;
    _probedAtMs = 0;
    _workerProbeInFlight = null;
    _scheduleProactiveRefresh();
  }

  Uri? get workerBaseUri => normalizeWorkerBaseUri(_workerUrl);
  bool get hasWorker => workerBaseUri != null;

  /// 最近一次有效探活的结果：null = 尚未探测或失败冷却已过，true = 可达，false = 冷却期内暂不可达。
  bool? get workerReachable {
    if (_probedWorkerUrl != _workerUrl) return null;
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    if (!isWorkerProbeCacheValid(
      reachable: _workerReachable,
      probedAtMs: _probedAtMs,
      nowMs: nowMs,
    )) {
      return null;
    }
    return _workerReachable;
  }

  /// 当前会话能否走 Worker：配置了合法地址且未处于不可达冷却期。
  bool get canUseWorker => hasWorker && workerReachable != false;

  bool get hasRefreshTicket =>
      _refreshTicket != null && _refreshTicket!.isNotEmpty;

  bool get hasValidToken =>
      _accessToken != null &&
      _accessToken!.isNotEmpty &&
      DateTime.now().millisecondsSinceEpoch < _expiresAtMs - 60000;

  /// 页面刚打开时，能否在不弹登录框的前提下自动恢复 Google 会话。
  bool get canAutoRestore =>
      hasValidToken || (canUseWorker && hasRefreshTicket);

  /// 探测 Cloudflare Worker `/health` 在当前网络是否可达（含 CORS 校验，默认 4.5 秒超时）。
  /// 走浏览器代理插件或 Worker 冷启动时可能耗时 2~4 秒，因此不把超时卡太死；
  /// 失败结果只缓存 60 秒（而非锁死整个会话），短暂抖动后可自动恢复。
  Future<bool> probeWorkerReachable({
    Duration timeout = const Duration(milliseconds: 4500),
    bool force = false,
  }) {
    final base = workerBaseUri;
    if (base == null) return Future.value(false);
    final urlSnapshot = _workerUrl;
    final cached = force ? null : workerReachable;
    if (cached != null) {
      return Future.value(cached);
    }
    final inFlight = _workerProbeInFlight;
    if (inFlight != null && _probedWorkerUrl == urlSnapshot) {
      return inFlight;
    }
    _probedWorkerUrl = urlSnapshot;
    final future = _doProbeWorker(base, urlSnapshot, timeout);
    _workerProbeInFlight = future;
    return future.whenComplete(() {
      if (identical(_workerProbeInFlight, future)) {
        _workerProbeInFlight = null;
      }
    });
  }

  Future<bool> _doProbeWorker(
    Uri base,
    String urlSnapshot,
    Duration timeout,
  ) async {
    final healthUri = buildWorkerHealthUri(base);
    final abort = AbortController();
    final timer = Timer(timeout, () => abort.abort());
    try {
      final response = await window
          .fetch(
            healthUri.toString().toJS,
            RequestInit(
              method: 'GET',
              cache: 'no-store',
              signal: abort.signal,
            ),
          )
          .toDart;
      final body = (await response.text().toDart).toDart;
      final ok = isWorkerHealthResponseOk(response.status, body);
      if (_workerUrl == urlSnapshot) {
        _workerReachable = ok;
        _probedAtMs = DateTime.now().millisecondsSinceEpoch;
      }
      if (!ok) {
        console.warn(
          '[Yinxia Cloud] Worker health check returned HTTP ${response.status}; falling back to GIS'
              .toJS,
        );
      }
      return ok;
    } on Object catch (e) {
      if (_workerUrl == urlSnapshot) {
        _workerReachable = false;
        _probedAtMs = DateTime.now().millisecondsSinceEpoch;
      }
      console.warn(
        '[Yinxia Cloud] Worker unreachable on current network; falling back to GIS: $e'
            .toJS,
      );
      return false;
    } finally {
      timer.cancel();
    }
  }

  /// 页面启动时消费 Worker OAuth 重定向回来的 `#yinxia_auth=...`（或错误），
  /// 并立刻从地址栏抹掉 fragment，防止留在历史记录里。
  ({bool signedIn, String? error}) consumeAuthRedirect() {
    final hash = window.location.hash;
    final parsed = parseWorkerAuthFragment(hash);
    if (parsed == null) return (signedIn: false, error: null);

    // 无论成功或失败，立刻从地址栏清掉敏感 fragment。
    try {
      final cleanUrl = Uri.base.removeFragment().toString();
      window.history.replaceState(null, '', cleanUrl);
    } on Object {
      // ignore
    }

    final expectedState = _storage.pendingOAuthState;
    _storage.pendingOAuthState = null;

    if (parsed.isError) {
      return (signedIn: false, error: parsed.error);
    }
    if (expectedState == null ||
        expectedState.isEmpty ||
        parsed.state != expectedState) {
      return (
        signedIn: false,
        error: yxTr('登录状态校验失败，请重新点击登录 Google Drive'),
      );
    }

    _setToken(parsed.accessToken!, parsed.expiresInSec);
    if (parsed.refreshTicket != null && parsed.refreshTicket!.isNotEmpty) {
      _refreshTicket = parsed.refreshTicket;
      _storage.savedRefreshTicket = parsed.refreshTicket;
    }
    _scheduleProactiveRefresh();
    unawaited(_pushTokenToSw(parsed.accessToken!));
    return (signedIn: true, error: null);
  }

  /// 发起 Cloudflare Worker 授权码登录（同页跳转，兼容桌面与 iOS Safari）。
  void startWorkerLogin() {
    final base = workerBaseUri;
    if (base == null) {
      throw StateError(yxTr('Cloudflare Worker 地址格式不正确（需以 https:// 开头）'));
    }
    final state = _randomHex(24);
    _storage.pendingOAuthState = state;
    final loginUri = buildWorkerLoginUri(
      base,
      returnTo: Uri.base,
      state: state,
    );
    window.location.assign(loginUri.toString());
  }

  /// 尝试静默恢复已登录会话：缓存令牌未过期直接返回 true；过期且有 Worker 票据时
  /// 静默调用 Worker `/oauth/refresh` 换新令牌；失败返回 false（不抛异常）。
  Future<bool> tryRestoreSession({bool forceProbe = false}) async {
    if (hasValidToken) {
      unawaited(_pushTokenToSw(_accessToken!));
      _scheduleProactiveRefresh();
      return true;
    }
    if (hasWorker && hasRefreshTicket) {
      if (!await probeWorkerReachable(force: forceProbe)) {
        return false;
      }
      try {
        await getAccessToken(forceRefresh: true, allowGisPopup: false);
        return true;
      } on Object catch (e) {
        console.warn('[Yinxia Cloud] silent Worker refresh failed: $e'.toJS);
        return false;
      }
    }
    return false;
  }

  void _setToken(String token, int expiresInSec) {
    _accessToken = token;
    _expiresAtMs = DateTime.now().millisecondsSinceEpoch + expiresInSec * 1000;
    _storage.saveCachedToken(token: token, expiresAtMs: _expiresAtMs);
    _scheduleProactiveRefresh();
  }

  void _installVisibilityRefresh() {
    try {
      document.addEventListener(
        'visibilitychange',
        ((Event _) {
          if (document.hidden) return;
          if (!hasWorker || !hasRefreshTicket) return;
          if (!hasValidToken) {
            unawaited(tryRestoreSession(forceProbe: true));
          } else if (_accessToken != null) {
            // 浏览器休眠唤醒后顺手把有效令牌再同步给 Service Worker，防止 SW 重启丢内存态。
            unawaited(_pushTokenToSw(_accessToken!));
          }
        }).toJS,
      );
    } on Object {
      // ignore
    }
  }

  void _scheduleProactiveRefresh() {
    _proactiveRefreshTimer?.cancel();
    _proactiveRefreshTimer = null;
    if (!hasWorker || !hasRefreshTicket) return;
    final delayMs = computeProactiveRefreshDelayMs(
      _expiresAtMs,
      DateTime.now().millisecondsSinceEpoch,
    );
    if (delayMs == null) return;
    _proactiveRefreshTimer = Timer(Duration(milliseconds: delayMs), () {
      _proactiveRefreshTimer = null;
      if (!hasWorker || !hasRefreshTicket) return;
      unawaited(_runProactiveRefresh());
    });
  }

  Future<void> _runProactiveRefresh() async {
    try {
      if (await probeWorkerReachable(force: true)) {
        await getAccessToken(forceRefresh: true, allowGisPopup: false);
        return;
      }
    } on Object catch (e) {
      console.warn('[Yinxia Cloud] proactive Worker refresh failed: $e'.toJS);
    }
    // 休眠刚醒或网络瞬断时 2 分钟后再试一次，直到拿到新令牌或票据失效（401 会清票据）。
    if (hasWorker && hasRefreshTicket) {
      _proactiveRefreshTimer?.cancel();
      _proactiveRefreshTimer = Timer(const Duration(minutes: 2), () {
        _proactiveRefreshTimer = null;
        if (hasWorker && hasRefreshTicket) {
          unawaited(_runProactiveRefresh());
        }
      });
    }
  }

  static String _randomHex(int bytesLen) {
    final rand = Random.secure();
    final buf = StringBuffer();
    for (var i = 0; i < bytesLen; i++) {
      buf.write(rand.nextInt(256).toRadixString(16).padLeft(2, '0'));
    }
    return buf.toString();
  }

  /// 向浏览器注册极薄音频代理 Service Worker（`drive_audio_sw.js`）。
  Future<bool> registerAudioServiceWorker() {
    return _swInit ??= _doRegisterAudioServiceWorker();
  }

  Future<bool> _doRegisterAudioServiceWorker() async {
    try {
      final swContainer = window.navigator.serviceWorker;
      final swUri = _baseDirUri().resolve('drive_audio_sw.js');
      final reg = await swContainer
          .register(
            swUri.toString().toJS,
            RegistrationOptions(updateViaCache: 'none'),
          )
          .toDart;
      _swScope = reg.scope;
      await swContainer.ready.toDart;
      // 首次注册时 clients.claim() 触发 controllerchange 可能稍晚于 ready，最多等 2 秒。
      if (swContainer.controller == null) {
        final claimed = Completer<void>();
        late final JSFunction listener;
        listener = ((Event _) {
          if (!claimed.isCompleted) claimed.complete();
        }).toJS;
        swContainer.addEventListener('controllerchange', listener);
        try {
          await claimed.future.timeout(const Duration(seconds: 2));
        } on TimeoutException {
          // 没接管住时走 Blob 兜底。
        } finally {
          swContainer.removeEventListener('controllerchange', listener);
        }
      }
      _swReady = swContainer.controller != null;
      if (_swReady && _accessToken != null) {
        await _pushTokenToSw(_accessToken!);
      }
      return _swReady;
    } on Object catch (e) {
      console.warn('[Yinxia Cloud] SW register failed: $e'.toJS);
      _swReady = false;
      return false;
    }
  }

  Future<bool> _pushTokenToSw(String token) async {
    try {
      final controller = window.navigator.serviceWorker.controller;
      if (controller == null) {
        _swReady = false;
        return false;
      }
      // 经 MessageChannel 等 SW 明确回 {ok: true}，避免 SW 刚休眠唤醒时 fetch 先到、
      // 拿到空令牌直接回 401。
      final channel = MessageChannel();
      final ack = Completer<bool>();
      channel.port1.onmessage = ((MessageEvent _) {
        if (!ack.isCompleted) ack.complete(true);
      }).toJS;
      final msg = JSObject()
        ..['type'] = 'setToken'.toJS
        ..['token'] = token.toJS;
      controller.postMessage(msg, [channel.port2].toJS);
      final ok = await ack.future
          .timeout(const Duration(seconds: 2), onTimeout: () => false);
      channel.port1.close();
      _swReady = ok;
      if (ok) _lastPushedToken = token;
      return ok;
    } on Object catch (e) {
      console.warn('[Yinxia Cloud] SW setToken failed: $e'.toJS);
      _swReady = false;
      _lastPushedToken = null;
      return false;
    }
  }

  /// 获取当前有效的 Google access_token：
  ///   1. 缓存未过期直接返回；
  ///   2. 配了 Worker 且持有续期票据时经 Worker `/oauth/refresh` 静默换新令牌；
  ///   3. 若 [allowGisPopup] 为 false（启动自动恢复阶段），直接清理失效缓存并抛错，
  ///      避免无用户点击时弹 GIS 被浏览器静默拦截而永久转圈；
  ///   4. 否则走纯前端 GIS 获取令牌，并缓存到 localStorage（1 小时内刷新免重登）。
  Future<String> getAccessToken({
    bool forceRefresh = false,
    bool interactive = false,
    bool allowGisPopup = true,
  }) async {
    if (!forceRefresh && hasValidToken) {
      return _accessToken!;
    }
    if (!interactive && canUseWorker && hasRefreshTicket) {
      if (await probeWorkerReachable()) {
        try {
          return await (_refreshInFlight ??=
              _refreshViaWorker().whenComplete(() => _refreshInFlight = null));
        } on Object {
          // 若是当前网络连不上 Worker 导致失败，且允许弹窗并配了 Client ID，
          // 则平滑降级到下方纯前端 GIS；若是 401 或静默阶段则直接抛回。
          if (workerReachable != false || !allowGisPopup || _clientId.isEmpty) {
            rethrow;
          }
        }
      }
    }
    if (!allowGisPopup) {
      clearCachedToken();
      throw StateError(yxTr('登录状态已过期，请点击重新登录 Google Drive'));
    }
    if (_clientId.isEmpty) {
      throw StateError(
        hasWorker
            ? yxTr('登录状态已失效，请重新点击登录 Google Drive')
            : yxTr('请先填写 Google OAuth Web Client ID'),
      );
    }
    await _waitForGis();
    final result = await _requestTokenViaGis(
      clientId: _clientId,
      prompt: interactive ? 'select_account' : '',
    ).timeout(
      const Duration(seconds: 90),
      onTimeout: () => throw StateError(yxTr('Google 登录超时或弹窗被拦截，请重试')),
    );
    _setToken(result.token, result.expiresInSec);
    await _pushTokenToSw(result.token);
    return result.token;
  }

  /// 仅清理当前缓存的短期 access_token（不动 refreshTicket 与同步密钥）。
  void clearCachedToken() {
    _accessToken = null;
    _expiresAtMs = 0;
    _storage.clearCachedToken();
  }

  Future<String> _refreshViaWorker() async {
    final base = workerBaseUri;
    final ticket = _refreshTicket;
    if (base == null || ticket == null || ticket.isEmpty) {
      throw StateError(yxTr('缺少 Worker 续期票据，请重新登录'));
    }
    final uri = base.replace(path: '${base.path}/oauth/refresh');
    final jsHeaders = JSObject()..['Content-Type'] = 'application/json'.toJS;
    final abort = AbortController();
    final timer = Timer(const Duration(seconds: 10), () => abort.abort());
    final Response response;
    try {
      final init = RequestInit(
        method: 'POST',
        headers: jsHeaders,
        body: jsonEncode({'ticket': ticket}).toJS,
        signal: abort.signal,
      );
      response = await window.fetch(uri.toString().toJS, init).toDart;
    } on Object {
      // 网络断开、被公司代理拦截或超时：记为短期不可达（60s 后可重试），避免单次抖动锁死。
      _probedWorkerUrl = _workerUrl;
      _workerReachable = false;
      _probedAtMs = DateTime.now().millisecondsSinceEpoch;
      throw StateError(
          yxTr('连接 Cloudflare Worker 超时，请检查网络或清空 Worker 地址改用直连登录'));
    } finally {
      timer.cancel();
    }
    final text = (await response.text().toDart).toDart;
    Map<String, dynamic>? decoded;
    try {
      final raw = jsonDecode(text);
      if (raw is Map<String, dynamic>) decoded = raw;
    } on Object {
      // ignore
    }
    if (response.status == 401) {
      // 票据失效或已被用户在 Google 侧吊销：清掉本地票据和缓存令牌。
      _refreshTicket = null;
      _accessToken = null;
      _expiresAtMs = 0;
      _storage.savedRefreshTicket = null;
      _storage.clearCachedToken();
      final msg =
          decoded?['message'] as String? ?? yxTr('Google 长期登录已过期，请重新登录');
      throw StateError(msg);
    }
    if (response.status < 200 || response.status >= 300) {
      final msg = decoded?['message'] as String? ??
          yxTr('续期服务返回 HTTP {status}', {'status': response.status});
      throw StateError(msg);
    }
    final token = decoded?['access_token'] as String? ?? '';
    if (token.isEmpty) {
      throw StateError(yxTr('续期服务未返回有效访问令牌'));
    }
    final expRaw = decoded?['expires_in'];
    final expSec = expRaw is num ? expRaw.toInt() : 3600;
    final nextTicket = decoded?['ticket'];
    if (nextTicket is String && nextTicket.isNotEmpty) {
      _refreshTicket = nextTicket;
      _storage.savedRefreshTicket = nextTicket;
    }
    _setToken(token, expSec);
    await _pushTokenToSw(token);
    console.log('[Yinxia Cloud] refreshed token via Worker'.toJS);
    return token;
  }

  /// 同步音频本地缓存开关与单文件上限给 Service Worker（§24.10）。
  Future<bool> pushCacheConfigToSw({
    required bool enabled,
    required int maxFileBytes,
  }) async {
    final controller = window.navigator.serviceWorker.controller;
    if (controller == null) return false;
    final completer = Completer<bool>();
    try {
      final channel = MessageChannel();
      channel.port1.onmessage = ((MessageEvent _) {
        if (!completer.isCompleted) completer.complete(true);
      }).toJS;
      final msg = JSObject()
        ..['type'] = 'setCacheConfig'.toJS
        ..['enabled'] = enabled.toJS
        ..['maxFileBytes'] = maxFileBytes.toJS;
      controller.postMessage(msg, [channel.port2].toJS);
      return await completer.future.timeout(
        const Duration(seconds: 2),
        onTimeout: () => false,
      );
    } on Object {
      return false;
    }
  }

  /// 当音频已经命中本地 Cache Storage 且 SW 已接管时，免登录直接拼出 SW 代理 URL。
  Future<String?> buildCachedSwAudioUrl(
    String fileId, {
    String? format,
    int size = 0,
  }) async {
    if (window.navigator.serviceWorker.controller == null) {
      await registerAudioServiceWorker();
    }
    if (window.navigator.serviceWorker.controller == null) return null;
    return _buildSwUrl(fileId, format: format, size: size);
  }

  /// 为 `<audio>` 解析一首歌的播放地址：优先走 Service Worker 流式代理（支持 206
  /// Range 拖进度与顺手本地缓存），SW 未就绪或 [preferBlob] 为真时走 `fetch` + `Blob URL`。
  Future<String?> resolveAudioUrl(
    String fileId,
    DriveWebApi drive, {
    String? format,
    int size = 0,
    bool preferBlob = false,
    Future<void> Function(Uint8List bytes, String mime)? onDownloadedFallback,
  }) async {
    final token = await getAccessToken(forceRefresh: false);
    if (!preferBlob) {
      if (window.navigator.serviceWorker.controller == null) {
        await registerAudioServiceWorker();
      }
      if (window.navigator.serviceWorker.controller != null) {
        final acked = _swReady && _lastPushedToken == token
            ? true
            : await _pushTokenToSw(token);
        if (acked) {
          final url = _buildSwUrl(fileId, format: format, size: size);
          console.log('[Yinxia Cloud] audio -> SW: $url'.toJS);
          return url;
        }
      }
    }
    return downloadAudioAsBlobUrl(
      fileId,
      drive,
      format: format,
      onDownloaded: onDownloadedFallback,
    );
  }

  /// 直接拉取整首音频为 Blob URL（用于无 SW 或 iOS WKWebView 媒体进程绕过 SW 时的自动降级）。
  Future<String> downloadAudioAsBlobUrl(
    String fileId,
    DriveWebApi drive, {
    String? format,
    Future<void> Function(Uint8List bytes, String mime)? onDownloaded,
  }) async {
    final mime = _audioMimeType(format);
    console.log('[Yinxia Cloud] audio -> Blob fetch $fileId ($mime)'.toJS);
    final bytes = await drive.downloadFileBytes(fileId);
    if (onDownloaded != null) {
      unawaited(
        onDownloaded(bytes, mime ?? 'application/octet-stream')
            .catchError((Object _) {}),
      );
    }
    _revokeLastBlob();
    final blob = mime != null
        ? Blob([bytes.toJS].toJS, BlobPropertyBag(type: mime))
        : Blob([bytes.toJS].toJS);
    final url = URL.createObjectURL(blob);
    _lastBlobUrl = url;
    console.log(
        '[Yinxia Cloud] audio -> Blob ready (${bytes.length} bytes, $mime)'
            .toJS);
    return url;
  }

  String _buildSwUrl(String fileId, {String? format, int size = 0}) {
    final mime = _audioMimeType(format);
    final ext = _audioPathExtension(format);
    final scopeBase = _swScope != null && _swScope!.isNotEmpty
        ? Uri.parse(_swScope!)
        : _baseDirUri();
    final params = <String, String>{
      if (mime != null) 'mime': mime,
      if (size > 0) 'size': '$size',
    };
    final pathSegment = ext != null
        ? '${Uri.encodeComponent(fileId)}.$ext'
        : Uri.encodeComponent(fileId);
    return scopeBase
        .resolve('drive-audio/$pathSegment')
        .replace(queryParameters: params.isEmpty ? null : params)
        .toString();
  }

  static String? _audioPathExtension(String? format) {
    switch (format?.trim().toLowerCase()) {
      case 'flac':
        return 'flac';
      case 'mp3':
        return 'mp3';
      case 'm4a':
      case 'aac':
      case 'alac':
        return 'm4a';
      case 'mp4':
        return 'mp4';
      case 'wav':
        return 'wav';
      case 'ogg':
        return 'ogg';
      case 'opus':
        return 'opus';
      case 'webm':
        return 'webm';
      default:
        return null;
    }
  }

  static Uri _baseDirUri() {
    final base = Uri.base;
    if (base.path.endsWith('/')) return base.replace(query: '', fragment: '');
    return base.replace(path: '${base.path}/', query: '', fragment: '');
  }

  static String? _audioMimeType(String? format) {
    switch (format?.trim().toLowerCase()) {
      case 'flac':
        return 'audio/flac';
      case 'mp3':
        return 'audio/mpeg';
      case 'm4a':
      case 'mp4':
      case 'aac':
      case 'alac':
        return 'audio/mp4';
      case 'wav':
        return 'audio/wav';
      case 'ogg':
      case 'opus':
        return 'audio/ogg';
      case 'webm':
        return 'audio/webm';
      default:
        return null;
    }
  }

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

  void signOut() {
    _proactiveRefreshTimer?.cancel();
    _proactiveRefreshTimer = null;
    final tok = _accessToken;
    final ticket = _refreshTicket;
    final worker = workerBaseUri;
    _accessToken = null;
    _expiresAtMs = 0;
    _refreshTicket = null;
    _storage.clearCachedToken();
    _storage.savedRefreshTicket = null;
    _storage.pendingOAuthState = null;
    _revokeLastBlob();
    _lastPushedToken = null;
    unawaited(_pushTokenToSw(''));

    if (worker != null && ticket != null && ticket.isNotEmpty) {
      final uri = worker.replace(path: '${worker.path}/oauth/revoke');
      final jsHeaders = JSObject()..['Content-Type'] = 'application/json'.toJS;
      final init = RequestInit(
        method: 'POST',
        headers: jsHeaders,
        body: jsonEncode({'ticket': ticket}).toJS,
      );
      unawaited(window
          .fetch(uri.toString().toJS, init)
          .toDart
          .then<void>((_) {}, onError: (Object _) {}));
    } else if (tok != null && tok.isNotEmpty) {
      try {
        final oauth2 = _gisOAuth2();
        if (oauth2 != null) {
          oauth2.callMethod('revoke'.toJS, tok.toJS);
        }
      } on Object {
        // ignore
      }
    }
  }

  static JSObject? _gisOAuth2() {
    final google = globalContext['google'];
    if (google == null || !google.typeofEquals('object')) return null;
    final accounts = (google as JSObject)['accounts'];
    if (accounts == null || !accounts.typeofEquals('object')) return null;
    final oauth2 = (accounts as JSObject)['oauth2'];
    if (oauth2 == null || !oauth2.typeofEquals('object')) return null;
    return oauth2 as JSObject;
  }

  static Future<void> _waitForGis() async {
    for (var i = 0; i < 40; i++) {
      if (_gisOAuth2() != null) return;
      await Future<void>.delayed(const Duration(milliseconds: 150));
    }
    throw StateError(
      yxTr('没加载出 Google 登录脚本（accounts.google.com）。请确认网络代理已开启后刷新页面。'),
    );
  }

  static Future<({String token, int expiresInSec})> _requestTokenViaGis({
    required String clientId,
    required String prompt,
  }) {
    final oauth2 = _gisOAuth2();
    if (oauth2 == null) {
      return Future.error(StateError(yxTr('Google 登录组件未就绪')));
    }
    final completer = Completer<({String token, int expiresInSec})>();

    void onToken(JSAny? raw) {
      if (completer.isCompleted) return;
      if (raw == null || !raw.typeofEquals('object')) {
        completer.completeError(StateError(yxTr('Google 登录返回为空')));
        return;
      }
      final obj = raw as JSObject;
      final err = obj['error'];
      if (err != null && !err.isUndefinedOrNull) {
        final desc = obj['error_description']?.dartify()?.toString() ??
            err.dartify().toString();
        completer.completeError(
            StateError(yxTr('Google 授权失败：{desc}', {'desc': desc})));
        return;
      }
      final tok = obj['access_token']?.dartify()?.toString() ?? '';
      if (tok.isEmpty) {
        completer.completeError(StateError(yxTr('Google 未返回访问令牌')));
        return;
      }
      final expRaw = obj['expires_in']?.dartify();
      final expInt = expRaw is num
          ? expRaw.toInt()
          : (expRaw is String ? int.tryParse(expRaw) ?? 0 : 0);
      final exp = expInt > 120 ? expInt : 3600;
      completer.complete((token: tok, expiresInSec: exp));
    }

    void onError(JSAny? raw) {
      if (completer.isCompleted) return;
      final msg = raw?.dartify()?.toString() ?? yxTr('弹窗被拦截或用户取消');
      completer
          .completeError(StateError(yxTr('Google 授权未完成：{msg}', {'msg': msg})));
    }

    final cfg = JSObject()
      ..['client_id'] = clientId.toJS
      ..['scope'] = _kCloudScopes.toJS
      ..['callback'] = onToken.toJS
      ..['error_callback'] = onError.toJS;

    final tokenClient =
        oauth2.callMethod<JSObject>('initTokenClient'.toJS, cfg);
    final reqCfg = JSObject()..['prompt'] = prompt.toJS;
    tokenClient.callMethod('requestAccessToken'.toJS, reqCfg);
    return completer.future;
  }
}
