// design.md §24.3 / §24.4：浏览器侧的 Google Identity Services 授权、
// drive_audio_sw.js 音频流式代理注册、Blob URL 兜底与 localStorage 状态持久化。
// 只有 web_main.dart 导入它（依赖 package:web）。
import 'dart:async';
import 'dart:convert';
import 'dart:js_interop';
import 'dart:js_interop_unsafe';
import 'dart:math';
import 'dart:typed_data';

import 'package:web/web.dart' hide WebTransport;

import 'drive_web_api.dart';

const _kCloudScopes = 'https://www.googleapis.com/auth/drive.readonly '
    'https://www.googleapis.com/auth/drive.appdata';

const _kKeyMode = 'yinxia.cloud.mode';
const _kKeyClientId = 'yinxia.cloud.clientId';
const _kKeyDeviceId = 'yinxia.cloud.deviceId';
const _kKeyLibraryId = 'yinxia.cloud.libraryId';
const _kKeySyncKey = 'yinxia.cloud.syncKey';

/// 浏览器 localStorage 里保存的云端模式状态（不包含 Google access_token）。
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

  String? get savedMode => _read(_kKeyMode);
  set savedMode(String? v) => _write(_kKeyMode, v);

  String? get savedClientId => _read(_kKeyClientId);
  set savedClientId(String? v) => _write(_kKeyClientId, v);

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

/// Google Identity Services 纯前端授权 + Service Worker 音频流式代理管理。
class BrowserGoogleAuth {
  BrowserGoogleAuth({required String clientId}) : _clientId = clientId;

  String _clientId;
  String? _accessToken;
  int _expiresAtMs = 0;
  bool _swReady = false;
  String? _swScope;
  Future<bool>? _swInit;
  String? _lastBlobUrl;

  String get clientId => _clientId;
  set clientId(String value) => _clientId = value.trim();

  bool get hasValidToken =>
      _accessToken != null &&
      _accessToken!.isNotEmpty &&
      DateTime.now().millisecondsSinceEpoch < _expiresAtMs - 60000;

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
      return ok;
    } on Object catch (e) {
      console.warn('[Yinxia Cloud] SW setToken failed: $e'.toJS);
      _swReady = false;
      return false;
    }
  }

  /// 获取当前有效的 Google access_token；过期或 [forceRefresh] 时经 GIS 续期。
  Future<String> getAccessToken({
    bool forceRefresh = false,
    bool interactive = false,
  }) async {
    if (!forceRefresh && hasValidToken) {
      return _accessToken!;
    }
    if (_clientId.isEmpty) {
      throw StateError('请先填写 Google OAuth Web Client ID');
    }
    await _waitForGis();
    final result = await _requestTokenViaGis(
      clientId: _clientId,
      prompt: interactive ? 'select_account' : '',
    );
    _accessToken = result.token;
    _expiresAtMs =
        DateTime.now().millisecondsSinceEpoch + result.expiresInSec * 1000;
    await _pushTokenToSw(result.token);
    return result.token;
  }

  /// 为 `<audio>` 解析一首歌的播放地址：优先走 Service Worker 流式代理（支持 206
  /// Range 拖进度），SW 未就绪时自动退化为 `fetch` + `Blob URL`。
  Future<String?> resolveAudioUrl(
    String fileId,
    DriveWebApi drive, {
    String? format,
    int size = 0,
  }) async {
    final token = await getAccessToken(forceRefresh: false);
    await registerAudioServiceWorker();
    final mime = _audioMimeType(format);
    if (window.navigator.serviceWorker.controller != null) {
      final acked = await _pushTokenToSw(token);
      if (acked) {
        final scopeBase = _swScope != null && _swScope!.isNotEmpty
            ? Uri.parse(_swScope!)
            : _baseDirUri();
        final params = <String, String>{
          if (mime != null) 'mime': mime,
          if (size > 0) 'size': '$size',
        };
        final url = scopeBase
            .resolve('drive-audio/${Uri.encodeComponent(fileId)}')
            .replace(queryParameters: params.isEmpty ? null : params);
        console.log('[Yinxia Cloud] audio -> SW: $url'.toJS);
        return url.toString();
      }
    }
    // 兜底：不支持 SW 或未能接管时拉整首成带标准音频 MIME 的 Blob URL。
    console.warn(
        '[Yinxia Cloud] SW unavailable, falling back to Blob URL for $fileId'
            .toJS);
    final bytes = await drive.downloadFileBytes(fileId);
    _revokeLastBlob();
    final blob = mime != null
        ? Blob([bytes.toJS].toJS, BlobPropertyBag(type: mime))
        : Blob([bytes.toJS].toJS);
    final url = URL.createObjectURL(blob);
    _lastBlobUrl = url;
    console.log(
        '[Yinxia Cloud] audio -> Blob (${bytes.length} bytes, $mime)'.toJS);
    return url;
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
    final tok = _accessToken;
    _accessToken = null;
    _expiresAtMs = 0;
    _revokeLastBlob();
    unawaited(_pushTokenToSw(''));
    if (tok != null && tok.isNotEmpty) {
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
      '没加载出 Google 登录脚本（accounts.google.com）。请确认网络代理已开启后刷新页面。',
    );
  }

  static Future<({String token, int expiresInSec})> _requestTokenViaGis({
    required String clientId,
    required String prompt,
  }) {
    final oauth2 = _gisOAuth2();
    if (oauth2 == null) {
      return Future.error(StateError('Google 登录组件未就绪'));
    }
    final completer = Completer<({String token, int expiresInSec})>();

    void onToken(JSAny? raw) {
      if (completer.isCompleted) return;
      if (raw == null || !raw.typeofEquals('object')) {
        completer.completeError(StateError('Google 登录返回为空'));
        return;
      }
      final obj = raw as JSObject;
      final err = obj['error'];
      if (err != null && !err.isUndefinedOrNull) {
        final desc = obj['error_description']?.dartify()?.toString() ??
            err.dartify().toString();
        completer.completeError(StateError('Google 授权失败：$desc'));
        return;
      }
      final tok = obj['access_token']?.dartify()?.toString() ?? '';
      if (tok.isEmpty) {
        completer.completeError(StateError('Google 未返回访问令牌'));
        return;
      }
      final expRaw = obj['expires_in']?.dartify();
      final exp = expRaw is num ? expRaw.toInt() : 3600;
      completer.complete((token: tok, expiresInSec: exp));
    }

    void onError(JSAny? raw) {
      if (completer.isCompleted) return;
      final msg = raw?.dartify()?.toString() ?? '弹窗被拦截或用户取消';
      completer.completeError(StateError('Google 授权未完成：$msg'));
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
