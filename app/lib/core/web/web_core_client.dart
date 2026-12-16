// design.md §23.2「WebCoreClient」/ §23.4：网页那一端的 CoreClient——经 HTTP 调
// 电脑上的网页服务（features/webservice/web_service.dart）。
//
// 这一层只有协议，不碰平台：发请求、开事件流（SSE）都经 [WebTransport]，网页上
// 用 package:web 实现一份（fetch + EventSource，§23.8 第 6 步），原生端的用例里
// 用 dart:io 实现一份。于是这个文件在浏览器里编得过，也不进「网页上编不了的
// 文件」那张基线（test/web_compat_test.dart）。
//
//   call    = POST /api/call，回的是核心的信封：成功拆出 data；失败按信封里的
//             error 抛 CoreException（和桌面同一种异常，页面里的错误处理不用
//             分平台）；401 抛 WebSessionException，界面回到配对页。
//   events  = GET /api/events。每次（重）连上之后补发一条 library.changed 和一条
//             scan.done：断线期间漏掉的事件靠这一下让各个列表重查一遍、扫描
//             进度重读一次，服务端不用缓存历史（§23.2「事件怎么到网页」）。
//   lyrics  = GET /api/lyrics/{id}（不在 CoreClient 接口上：桌面那一边直接问核心）。
import 'dart:async';
import 'dart:convert';

import 'package:yinxia/l10n/yx_l10n.dart';

import '../core_client.dart';
import '../ffi/core_envelope.dart' show unwrapEnvelope;
import '../models/lyrics.dart';
import '../ffi/core_methods.dart' show CoreEvents;

/// 传输层交回来的一个 HTTP 响应。
class WebHttpResponse {
  const WebHttpResponse(this.status, this.body);

  final int status;
  final String body;
}

/// 事件流交上来的东西：连上了，或者收到一条事件（[WebStreamData.payload] 是
/// SSE 那条事件的 data 内容，一个 JSON 对象）。
sealed class WebStreamEvent {
  const WebStreamEvent();
}

class WebStreamConnected extends WebStreamEvent {
  const WebStreamConnected();
}

class WebStreamData extends WebStreamEvent {
  const WebStreamData(this.payload);

  final String payload;
}

/// 怎么发 HTTP 请求、怎么开事件流。两个平台各实现一份（文件头）。
abstract class WebTransport {
  /// 发一个请求，拿到状态码和响应体（文本）。
  Future<WebHttpResponse> request(
    String method,
    Uri uri, {
    Map<String, String> headers = const <String, String>{},
    String? body,
  });

  /// 开事件流。连上时发一条 [WebStreamConnected]，之后每条事件一条
  /// [WebStreamData]；断了就结束（或者抛错），重连是 [WebCoreClient] 的事。
  Stream<WebStreamEvent> events(Uri uri);
}

/// 网页服务上一个接口的地址：只取 [base] 的协议 / 主机 / 端口，路径一律挂在
/// 根下（网页服务和网页文件由同一个 HttpServer 发，§23.5）。`path` 是去掉开头
/// 斜杠的那一段，比如 `api/call`。
Uri apiUri(Uri base, String path) => Uri(
      scheme: base.scheme,
      host: base.host,
      port: base.port,
      path: '/$path',
    );

/// 会话没了（服务回了 401）：浏览器还没配对，或者配对被解除了。界面回到配对页。
class WebSessionException implements Exception {
  const WebSessionException();

  @override
  String toString() => 'WebSessionException: ${yxTr('会话没了，要重新配对')}';
}

/// 网页端按曲目取歌词的统一接口：电脑网页服务（[WebCoreClient]）和静态云端模式
/// （`DriveWebCoreClient`，design.md §24）各自实现一份。
abstract class WebLyricsClient {
  Future<Lyrics?> lyrics(String trackId);
}

class WebCoreClient implements CoreClient, WebLyricsClient {
  WebCoreClient({
    required Uri base,
    required WebTransport transport,
    Duration reconnectDelay = const Duration(seconds: 2),
  })  : _base = base,
        _transport = transport,
        _reconnectDelay = reconnectDelay;

  /// 服务的根地址（`http://192.168.1.5:8730/`）。
  final Uri _base;
  final WebTransport _transport;
  final Duration _reconnectDelay;

  /// 用 Bearer 头带会话令牌。浏览器里靠 HttpOnly 的 cookie，用不着它；给用例和
  /// 不走 cookie 的调用方用。设了就每次请求都带。
  String? bearerToken;

  StreamSubscription<WebStreamEvent>? _subscription;
  Timer? _reconnectTimer;
  int _connections = 0;
  bool _disposed = false;

  /// 第一次有人听才去连事件流，最后一个不听了就断开（网页上的仓库层启动时
  /// 就会订阅，所以实际上一直连着）。
  late final StreamController<CoreEvent> _events =
      StreamController<CoreEvent>.broadcast(
          onListen: _connect, onCancel: _disconnect);

  Uri _uri(String path) => apiUri(_base, path);

  @override
  Future<Map<String, dynamic>> call(
    String method, [
    Map<String, dynamic> args = const <String, dynamic>{},
  ]) async {
    final response = await _transport.request(
      'POST',
      _uri('api/call'),
      headers: <String, String>{
        'content-type': 'application/json',
        if (bearerToken != null) 'authorization': 'Bearer $bearerToken',
      },
      body: jsonEncode(<String, dynamic>{'method': method, 'args': args}),
    );
    if (response.status == 401) throw const WebSessionException();
    if (response.status < 200 || response.status >= 300) {
      // 服务自己拒绝的（方法不在白名单里是 403 + method_not_allowed）带信封；
      // 别的（502、服务挂了）没有，记成 network。
      final error = _envelopeError(response.body);
      if (error != null) throw CoreException(error.$1, error.$2);
      throw CoreException(CoreErrorCodes.network,
          yxTr('网页服务回了 HTTP {status}', {'status': response.status}));
    }
    return unwrapEnvelope(response.body);
  }

  /// 一首歌的歌词（`GET /api/lyrics/{id}`，§23.2）：服务端按和桌面一样的顺序找
  /// ——电脑上改过的、核心给的（内嵌 / 同名 .lrc）、在线搜索——所以网页上看到的
  /// 和电脑上是同一份。没有歌词回 null（404）；会话没了、别的失败和 [call] 一样抛。
  @override
  Future<Lyrics?> lyrics(String trackId) async {
    final response = await _transport.request(
      'GET',
      _uri('api/lyrics/${Uri.encodeComponent(trackId)}'),
      headers: <String, String>{
        if (bearerToken != null) 'authorization': 'Bearer $bearerToken',
      },
    );
    if (response.status == 404) return null;
    if (response.status == 401) throw const WebSessionException();
    if (response.status != 200) {
      final error = _envelopeError(response.body);
      if (error != null) throw CoreException(error.$1, error.$2);
      throw CoreException(CoreErrorCodes.network,
          yxTr('网页服务回了 HTTP {status}', {'status': response.status}));
    }
    final decoded = jsonDecode(response.body);
    if (decoded is! Map<String, dynamic>) {
      throw CoreException(CoreErrorCodes.network, yxTr('网页服务回的歌词不是 JSON 对象'));
    }
    return Lyrics.fromJson(decoded);
  }

  static (String, String)? _envelopeError(String body) {
    try {
      final decoded = jsonDecode(body);
      if (decoded is Map<String, dynamic> && decoded['ok'] == false) {
        final error = decoded['error'];
        if (error is Map<String, dynamic> &&
            error['code'] is String &&
            error['message'] is String) {
          return (error['code'] as String, error['message'] as String);
        }
      }
    } on Object {
      // 不是 JSON：当没有信封
    }
    return null;
  }

  @override
  Stream<CoreEvent> get events => _events.stream;

  void _connect() {
    if (_disposed) return;
    _subscription = _transport.events(_uri('api/events')).listen(
      (event) {
        switch (event) {
          case WebStreamConnected():
            _connections++;
            // 第二次以后是重连：断线期间漏掉的事件靠补发这两条追平。
            if (_connections > 1) _emitCatchUp();
          case WebStreamData(:final payload):
            try {
              final decoded = jsonDecode(payload);
              if (decoded is Map<String, dynamic> &&
                  decoded['type'] is String) {
                final inner = decoded['payload'];
                _add(CoreEvent(
                  decoded['type'] as String,
                  inner is Map<String, dynamic>
                      ? inner
                      : Map<String, dynamic>.from(decoded),
                ));
              }
            } on Object {
              // 一条事件坏了不该掐掉整条流（和 FfiCoreClient 的 onEvent 一样）。
            }
        }
      },
      onError: (Object _) => _scheduleReconnect(),
      onDone: _scheduleReconnect,
    );
  }

  void _disconnect() {
    _reconnectTimer?.cancel();
    _reconnectTimer = null;
    unawaited(_subscription?.cancel());
    _subscription = null;
    _connections = 0;
  }

  void _scheduleReconnect() {
    if (_disposed || _reconnectTimer != null) return;
    _reconnectTimer = Timer(_reconnectDelay, () {
      _reconnectTimer = null;
      _connect();
    });
  }

  /// 重连之后补发：让各个列表重查一遍（library.changed，scope 留空 = 全部）、
  /// 扫描进度重读一次（scan.done）。
  void _emitCatchUp() {
    _add(CoreEvent(CoreEvents.libraryChanged, <String, dynamic>{
      'type': CoreEvents.libraryChanged,
      'scope': '',
    }));
    _add(CoreEvent(CoreEvents.scanDone, <String, dynamic>{
      'type': CoreEvents.scanDone,
      'state': 'done',
      'synthetic': true,
    }));
  }

  void _add(CoreEvent event) {
    if (!_events.isClosed) _events.add(event);
  }

  @override
  Future<void> dispose({
    Duration scanDrainTimeout = const Duration(seconds: 5),
  }) async {
    if (_disposed) return;
    _disposed = true;
    _disconnect();
    await _events.close();
  }
}
