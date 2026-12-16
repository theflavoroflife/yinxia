// design.md §23.1–§23.3：跑在 App 主 isolate 里的网页服务。
//
// 一个 dart:io 的 HttpServer，接口都在 §23.2 的表里：网页文件、健康检查、配对、
// 会话、`/api/call`（白名单内的核心方法）、`/api/events`（SSE）、音频、封面、
// 歌词。用的就是进程里那一个 CoreClient（不另开核心实例）。这一层只依赖
// dart:io 和纯 Dart 的模型，不 import Flutter 和 Riverpod——需要 App 侧东西的
// 地方（按曲目找音频、找歌词）都由回调交进来，所以同一个库以后能原样放进
// 无界面的 Linux 程序（§23.6）。
//
// 什么时候启动、用哪个端口、配对码怎么显示，是设置卡和 `YinxiaApp` 的事
// （§23.6、§23.8 第 7 步），这里不管。
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:yinxia/l10n/yx_l10n.dart';

import '../../core/core_client.dart';
import '../../core/ffi/core_methods.dart';
import 'pairing_code.dart';
import 'web_audio.dart';
import 'web_clients.dart';
import 'web_envelope.dart';
import 'web_method_policy.dart';
import 'web_sanitizers.dart';
import 'web_static.dart';

/// 按曲目 id 找出音频在哪：本地路径，或本机媒体代理的回环地址；null = 没有
/// 这首（回 404）。顺序和桌面的 TrackResolver 一样（§19.8.2），由 App 侧拼好
/// 交进来（§23.2「音频怎么取」第 1 条）。
typedef AudioLookup = Future<String?> Function(String trackId);

/// 按曲目 id 找歌词，回 `lyrics.get` 那种形状的 JSON（`{source, synced, lines}`）；
/// null = 没有。服务端跑和桌面同一条链（§23.4 的表里「歌词」那一行），所以也是
/// 回调交进来。
typedef LyricsLookup = Future<Map<String, dynamic>?> Function(String trackId);

/// 会话 cookie 的名字。
const kSessionCookie = 'yx_session';

/// `/api/call`、`/api/pair` 请求体的上限：参数里最长的是歌单里一串曲目 id，
/// 一百万字节足够；再大的多半是乱发。
const kMaxBodyBytes = 1024 * 1024;

/// 请求体超过上限之后还接着读多少（读完再回 413，对面才收得到）；超过这个数
/// 就不再读了，直接掐断连接。
const kMaxDrainBytes = 16 * 1024 * 1024;

class WebService {
  WebService({
    required CoreClient core,
    required String dataDir,
    required this.appVersion,
    required String webRoot,
    AudioLookup? audio,
    LyricsLookup? lyrics,
    void Function(String method)? onWrite,
    DateTime Function()? now,
    void Function()? onClientsChanged,
  })  : _core = core,
        _static = WebStatic(webRoot),
        _audio = audio,
        _lyrics = lyrics,
        _onWrite = onWrite,
        _now = now ?? DateTime.now,
        _pairing = PairingCodes(),
        clients = WebClientStore(
            filePath: '$dataDir/web-clients.json',
            now: now,
            onChanged: onClientsChanged);

  final CoreClient _core;
  final WebStatic _static;
  final AudioLookup? _audio;
  final LyricsLookup? _lyrics;
  final String appVersion;

  /// 浏览器改了电脑上的资料（`/api/call` 里放行的写方法成了，§23.2「放行
  /// （写）」）之后调一声，参数是那个方法名。App 侧拿它去戳同步触发器——在网页
  /// 上收藏、建歌单，和电脑上改的一样要安排一轮同步（§19.2 #12）。歌词、封面
  /// 和读方法不调。
  final void Function(String method)? _onWrite;
  final DateTime Function() _now;
  final PairingCodes _pairing;

  /// 配过对的浏览器（§23.3「会话」）。设置卡用它列名单、解除。
  final WebClientStore clients;

  HttpServer? _server;
  HttpClient? _upstream;

  /// 开着的事件流（`/api/events`）连接。它们的套接字是自己管的（见 [_events]），
  /// HttpServer 不再管它们，停服务时要自己收。
  final Set<Socket> _streams = <Socket>{};

  /// 正在监听的端口；没在跑时为 null。
  int? get port => _server?.port;

  /// 开着的事件流条数（正开着网页的浏览器数）。用例用它确认断开之后不漏订阅。
  int get openEventStreams => _streams.length;

  /// 绑到 [host]（缺省所有网卡；用例里传 `127.0.0.1`）的 [port]（缺省 8730，
  /// 用例里传 0 让系统挑一个）。返回实际监听的端口。
  Future<int> start({String host = '0.0.0.0', int port = 8730}) async {
    if (_server != null) throw StateError('网页服务已经在运行');
    await clients.load();
    final address = switch (host) {
      '0.0.0.0' => InternetAddress.anyIPv4,
      '127.0.0.1' => InternetAddress.loopbackIPv4,
      _ => InternetAddress(host),
    };
    final server = await HttpServer.bind(address, port);
    _upstream = HttpClient()..autoUncompress = false;
    _server = server;
    server.listen((request) => unawaited(_handle(request)));
    return server.port;
  }

  Future<void> stop() async {
    _pairing.clear();
    for (final socket in _streams.toList()) {
      socket.destroy();
    }
    final server = _server;
    _server = null;
    await server?.close(force: true);
    _upstream?.close(force: true);
    _upstream = null;
  }

  /// 从电脑上出一个配对码（只有进程内能调，没有任何 HTTP 接口能要配对码）。
  /// 同一时间只有一个，再出一个前一个作废。
  String issuePairingCode() =>
      _pairing.issue(nowMs: _now().millisecondsSinceEpoch);

  /// 配对码有效期到什么时候；没有码时为 null。
  DateTime? get pairingCodeExpiresAt {
    final ms = _pairing.expiresAtMs;
    return ms == null ? null : DateTime.fromMillisecondsSinceEpoch(ms);
  }

  Future<void> revokeClient(String token) => clients.revoke(token);

  // ---------------------------------------------------------------- 路由

  Future<void> _handle(HttpRequest request) async {
    final response = request.response;
    response.headers.set('Referrer-Policy', 'no-referrer');
    response.headers.set('X-Content-Type-Options', 'nosniff');
    try {
      await _route(request);
    } on Object catch (error) {
      // 处理到一半出错：头还没发出去就回 500；发出去了只能掐断连接。
      await _fail(response, error);
    }
  }

  Future<void> _route(HttpRequest request) async {
    final response = request.response;
    final path = request.uri.path;
    if (path == '/api/health') return _health(request);
    // 改东西的请求必须同源（§23.3）。浏览器发跨站的 POST 一定带 Origin；
    // curl 这类工具不带，不拦——它们不会被别的网页借用。
    final stateChanging = request.method != 'GET' && request.method != 'HEAD';
    if (path.startsWith('/api/') && stateChanging && !_sameOrigin(request)) {
      sendEnvelopeError(response, HttpStatus.forbidden,
          code: WebErrorCodes.forbidden, message: yxTr('请求来自别的网页'));
      return await response.close();
    }
    if (path == '/api/pair') return _pair(request);
    if (path.startsWith('/api/')) {
      final client = await _authenticate(request);
      if (client == null) return;
      if (path == '/api/session') {
        if (request.method != 'GET') return _methodNotAllowed(response);
        return _sendJson(
            response, <String, dynamic>{'ok': true, 'name': client.name});
      }
      if (path == '/api/unpair') {
        if (request.method != 'POST') return _methodNotAllowed(response);
        await clients.revoke(client.token);
        response.headers.add(HttpHeaders.setCookieHeader,
            '$kSessionCookie=; HttpOnly; SameSite=Strict; Path=/; Max-Age=0');
        return _sendJson(response, <String, dynamic>{'ok': true});
      }
      if (path == '/api/call') {
        if (request.method != 'POST') return _methodNotAllowed(response);
        return _call(request);
      }
      if (path == '/api/events') {
        if (request.method != 'GET') return _methodNotAllowed(response);
        return _events(request);
      }
      if (path == '/api/cover') {
        if (request.method != 'GET') return _methodNotAllowed(response);
        return _cover(request);
      }
      final segments = request.uri.pathSegments;
      final id = segments.length == 3 ? segments[2] : null;
      if (id != null &&
          segments[1] == 'audio' &&
          (request.method == 'GET' || request.method == 'HEAD')) {
        return _serveTrackAudio(request, id);
      }
      if (id != null && segments[1] == 'lyrics') {
        if (request.method != 'GET') return _methodNotAllowed(response);
        return _serveTrackLyrics(request, id);
      }
      sendEnvelopeError(response, HttpStatus.notFound,
          code: CoreErrorCodes.notFound,
          message: yxTr('没有这个接口：{path}', {'path': path}));
      return await response.close();
    }
    if (await _static.serve(request)) return;
    response.statusCode = HttpStatus.notFound;
    response.headers.contentType = ContentType.text;
    response.write('Not found: ${request.uri.path}');
    await response.close();
  }

  Future<void> _health(HttpRequest request) async {
    final response = request.response;
    if (request.method != 'GET') return _methodNotAllowed(response);
    response.statusCode = HttpStatus.ok;
    response.headers.contentType = ContentType.json;
    response.write(jsonEncode(<String, dynamic>{
      'status': 'ok',
      'name': yxTr('音匣'),
      'version': appVersion,
    }));
    await response.close();
  }

  Future<void> _pair(HttpRequest request) async {
    final response = request.response;
    if (request.method != 'POST') return _methodNotAllowed(response);
    final body = await _readJsonObject(request);
    if (body == null) return;
    final code = body['code'];
    if (code is! String) {
      sendEnvelopeError(response, HttpStatus.badRequest,
          code: WebErrorCodes.badRequest, message: yxTr('缺 code'));
      return await response.close();
    }
    final name = body['name'];
    final address = request.connectionInfo?.remoteAddress.address ?? '';
    switch (_pairing.verify(
        code: code.trim(),
        address: address,
        nowMs: _now().millisecondsSinceEpoch)) {
      case PairingOutcome.blocked:
        sendEnvelopeError(response, HttpStatus.tooManyRequests,
            code: WebErrorCodes.tooManyRequests,
            message: yxTr('配对码输错太多次，一分钟后再试'));
        return await response.close();
      case PairingOutcome.rejected:
        sendEnvelopeError(response, HttpStatus.forbidden,
            code: WebErrorCodes.pairingRejected, message: yxTr('配对码不对或已过期'));
        return await response.close();
      case PairingOutcome.ok:
        final client = await clients.add(name: name is String ? name : '');
        response.headers.add(
          HttpHeaders.setCookieHeader,
          '$kSessionCookie=${client.token}; HttpOnly; SameSite=Strict; Path=/',
        );
        return _sendJson(
            response, <String, dynamic>{'ok': true, 'name': client.name});
    }
  }

  /// 带着有效会话的请求，回它对应的记录；没有会话（或会话已解除）回 401、回 null。
  Future<WebClient?> _authenticate(HttpRequest request) async {
    final response = request.response;
    var token = _cookieToken(request);
    token ??= _bearerToken(request);
    final client = token == null ? null : clients.find(token);
    if (client == null) {
      sendEnvelopeError(response, HttpStatus.unauthorized,
          code: WebErrorCodes.unauthorized, message: yxTr('先配对'));
      await response.close();
      return null;
    }
    unawaited(clients.touch(client).catchError((Object _) {}));
    return client;
  }

  static String? _cookieToken(HttpRequest request) {
    for (final cookie in request.cookies) {
      if (cookie.name == kSessionCookie && cookie.value.isNotEmpty) {
        return cookie.value;
      }
    }
    return null;
  }

  static String? _bearerToken(HttpRequest request) {
    final value = request.headers.value(HttpHeaders.authorizationHeader);
    if (value == null) return null;
    final match = RegExp(r'^Bearer\s+(\S+)$', caseSensitive: false)
        .firstMatch(value.trim());
    return match?[1];
  }

  static bool _sameOrigin(HttpRequest request) {
    final origin = request.headers.value('origin');
    if (origin == null) return true;
    final host = request.headers.value(HttpHeaders.hostHeader);
    if (host == null) return false;
    // 没有 HTTPS（§23.3），所以只认 http://<Host 头>。
    return origin.toLowerCase() == 'http://${host.toLowerCase()}';
  }

  Future<void> _call(HttpRequest request) async {
    final response = request.response;
    final body = await _readJsonObject(request);
    if (body == null) return;
    final method = body['method'];
    final args = body['args'];
    if (method is! String || (args != null && args is! Map<String, dynamic>)) {
      sendEnvelopeError(response, HttpStatus.badRequest,
          code: WebErrorCodes.badRequest,
          message: yxTr('请求体要是 {"method":"…","args":{…}}'));
      return await response.close();
    }
    final access = WebMethodPolicy.accessOf(method);
    if (access == WebMethodAccess.denied) {
      sendEnvelopeError(response, HttpStatus.forbidden,
          code: CoreErrorCodes.methodNotAllowed,
          message: yxTr('网页上不能调 {method}', {'method': method}));
      return await response.close();
    }
    final methodArgs = args ?? const <String, dynamic>{};
    final Map<String, dynamic> data;
    try {
      data = await _core.call(method, methodArgs);
    } on CoreException catch (e) {
      // 核心报错：HTTP 200 + 核心的信封，和 yx_call 回的一样（§23.2）。
      response.statusCode = HttpStatus.ok;
      response.headers.contentType = ContentType.json;
      response.headers.set(HttpHeaders.cacheControlHeader, 'no-store');
      response.write(jsonEncode(<String, dynamic>{
        'ok': false,
        'error': <String, dynamic>{'code': e.code, 'message': e.message},
      }));
      return await response.close();
    }
    // 写成了：告诉 App 侧（它去安排一轮同步）。回应用之前调，浏览器看到「好了」
    // 的时候同步已经排上了。
    if (access == WebMethodAccess.write) _onWrite?.call(method);
    final coverBase = _coverBase(request);
    _sendJson(response, <String, dynamic>{
      'ok': true,
      'data': sanitizeCoreResult(
        method: method,
        args: methodArgs,
        data: data,
        appVersion: appVersion,
        coverBase: coverBase,
      ),
    });
  }

  /// `/api/cover` 的地址，按请求的 Host 头拼（网页在哪个地址上打开，封面就用
  /// 哪个地址取，§23.2）。
  static Uri _coverBase(HttpRequest request) {
    final host = request.headers.value(HttpHeaders.hostHeader);
    final base = host == null ? null : Uri.tryParse('http://$host');
    if (base == null || !base.hasAuthority || base.host.isEmpty) {
      return Uri(
          scheme: 'http',
          host: '127.0.0.1',
          port: request.connectionInfo?.localPort,
          path: '/api/cover');
    }
    return base.replace(path: '/api/cover', query: null, fragment: null);
  }

  /// `/api/events`：SSE。响应头由 dart:io 写，之后的帧写在自己接过来的套接字上
  /// （分块传输，自己套分块的壳）。
  ///
  /// 这么绕一下是因为 dart:io 在响应进行期间察觉不到对端断开：读的那一边被暂停
  /// 了，写也一直「成功」，`response.done` 不触发——关一次页面就漏一条核心事件的
  /// 订阅。套接字接过来之后读的那一边是活的，对端一关（关页面、断网）就是
  /// onDone / onError，据此收摊。
  Future<void> _events(HttpRequest request) async {
    final response = request.response;
    response.statusCode = HttpStatus.ok;
    response.headers.contentType =
        ContentType('text', 'event-stream', charset: 'utf-8');
    response.headers.set(HttpHeaders.cacheControlHeader, 'no-store');
    response.headers.chunkedTransferEncoding = true;
    final socket = await response.detachSocket(writeHeaders: true);
    _streams.add(socket);

    var closed = false;
    late final StreamSubscription<Uint8List> reader;
    late final StreamSubscription<CoreEvent> subscription;
    late final Timer keepalive;
    void end() {
      if (closed) return;
      closed = true;
      keepalive.cancel();
      unawaited(subscription.cancel());
      unawaited(reader.cancel());
      _streams.remove(socket);
      socket.destroy();
    }

    void push(String frame) {
      if (closed) return;
      try {
        final bytes = utf8.encode(frame);
        socket.add(<int>[
          ...ascii.encode('${bytes.length.toRadixString(16)}\r\n'),
          ...bytes,
          13,
          10,
        ]);
      } on Object {
        end();
      }
    }

    reader = socket.listen((_) {}, onDone: end, onError: (Object _) => end());
    subscription = _core.events.listen((event) => push(_sseFrame(event)));
    // 对端一声不响地没了（拔网线）读的那一边不会知道：定时写一行注释探一下，
    // 写不出去（onError）就收摊。
    keepalive = Timer.periodic(
        const Duration(seconds: 30), (_) => push(': keepalive\n\n'));
    // 先发一行注释：浏览器那边的 onopen 来得早，用例也靠它知道服务端已经订上了。
    push(': connected\n\n');
  }

  static String _sseFrame(CoreEvent event) =>
      'data: ${jsonEncode(<String, dynamic>{
            'type': event.type,
            'payload': event.payload
          })}\n\n';

  Future<void> _cover(HttpRequest request) async {
    final response = request.response;
    final query = request.uri.queryParameters;
    final trackId = query['trackId'];
    final coverId = query['coverId'];
    if ((trackId == null) == (coverId == null)) {
      sendEnvelopeError(response, HttpStatus.badRequest,
          code: WebErrorCodes.badRequest,
          message: yxTr('trackId 和 coverId 二选一'));
      return await response.close();
    }
    final px = int.tryParse(query['px'] ?? '0');
    final Map<String, dynamic> data;
    try {
      data = await _core.call(CoreMethods.coverGet, <String, dynamic>{
        if (trackId != null) 'trackId': trackId,
        if (coverId != null) 'coverId': coverId,
        if (px != null) 'px': px,
      });
    } on CoreException catch (e) {
      sendEnvelopeError(
          response,
          e.code == CoreErrorCodes.notFound
              ? HttpStatus.notFound
              : HttpStatus.internalServerError,
          code: e.code,
          message: e.message);
      return await response.close();
    }
    final path = data['path'];
    final file = path is String ? File(path) : null;
    if (file == null || !await file.exists()) {
      sendEnvelopeError(response, HttpStatus.notFound,
          code: CoreErrorCodes.notFound, message: yxTr('没有封面'));
      return await response.close();
    }
    final length = await file.length();
    response.statusCode = HttpStatus.ok;
    response.headers
        .set(HttpHeaders.contentTypeHeader, _imageContentType(path));
    response.headers
        .set(HttpHeaders.cacheControlHeader, 'private, max-age=86400');
    response.contentLength = length;
    if (request.method == 'HEAD' || length == 0) return await response.close();
    try {
      await response.addStream(file.openRead());
      await response.close();
    } on Object {
      // 头发出去了才出错（文件被占、浏览器断开）：掐断连接。
      await _abort(response);
    }
  }

  Future<void> _serveTrackAudio(HttpRequest request, String trackId) async {
    String? source;
    final lookup = _audio;
    if (lookup != null) {
      try {
        source = await lookup(trackId);
      } on Object {
        source = null;
      }
    }
    await serveAudio(request,
        source: source, name: trackId, upstream: _upstream ?? HttpClient());
  }

  Future<void> _serveTrackLyrics(HttpRequest request, String trackId) async {
    final response = request.response;
    final lookup = _lyrics;
    if (lookup != null) {
      final found = await lookup(trackId);
      if (found != null) return _sendJson(response, found);
    }
    try {
      final data = await _core
          .call(CoreMethods.lyricsGet, <String, dynamic>{'trackId': trackId});
      return await _sendJson(response, data);
    } on CoreException catch (e) {
      sendEnvelopeError(
          response,
          e.code == CoreErrorCodes.notFound
              ? HttpStatus.notFound
              : HttpStatus.internalServerError,
          code: e.code,
          message: e.message);
      return await response.close();
    }
  }

  // ---------------------------------------------------------------- 共用

  static Future<void> _sendJson(
      HttpResponse response, Map<String, dynamic> json) async {
    response.statusCode = HttpStatus.ok;
    response.headers.contentType = ContentType.json;
    response.headers.set(HttpHeaders.cacheControlHeader, 'no-store');
    response.write(jsonEncode(json));
    await response.close();
  }

  static Future<void> _methodNotAllowed(HttpResponse response) async {
    response.statusCode = HttpStatus.methodNotAllowed;
    await response.close();
  }

  /// 读请求体，解析成 JSON 对象。太大、不是 JSON、不是对象：回 413 / 400、回 null。
  Future<Map<String, dynamic>?> _readJsonObject(HttpRequest request) async {
    final response = request.response;
    final builder = BytesBuilder(copy: false);
    var drained = 0;
    await for (final chunk in request) {
      if (builder.length <= kMaxBodyBytes) {
        builder.add(chunk);
      } else {
        // 超了：把剩下的读完再回 413。不读完就关连接，对面看到的常常是
        // 「连接被重置」而不是 413。只读到硬上限为止，再大的直接掐断。
        drained += chunk.length;
        if (drained > kMaxDrainBytes) break;
      }
    }
    if (builder.length > kMaxBodyBytes) {
      response.persistentConnection = false;
      sendEnvelopeError(response, HttpStatus.requestEntityTooLarge,
          code: WebErrorCodes.tooLarge, message: yxTr('请求体太大'));
      await response.close();
      return null;
    }
    try {
      final decoded = jsonDecode(utf8.decode(builder.takeBytes()));
      if (decoded is Map<String, dynamic>) return decoded;
    } on Object {
      // 下面统一回 400
    }
    sendEnvelopeError(response, HttpStatus.badRequest,
        code: WebErrorCodes.badRequest, message: yxTr('请求体不是 JSON 对象'));
    await response.close();
    return null;
  }

  static String _imageContentType(String path) {
    final dot = path.lastIndexOf('.');
    return switch (dot < 0 ? '' : path.substring(dot + 1).toLowerCase()) {
      'jpg' || 'jpeg' => 'image/jpeg',
      'webp' => 'image/webp',
      'gif' => 'image/gif',
      _ => 'image/png',
    };
  }

  /// 处理到一半出错。头还没发出去：回 500；发出去了（改状态码会抛）：掐断连接。
  static Future<void> _fail(HttpResponse response, Object error) async {
    try {
      sendEnvelopeError(response, HttpStatus.internalServerError,
          code: WebErrorCodes.internal,
          message: yxTr('服务内部出错：{error}', {'error': error}));
      await response.close();
    } on Object {
      await _abort(response);
    }
  }

  static Future<void> _abort(HttpResponse response) async {
    try {
      (await response.detachSocket()).destroy();
    } on Object {
      // 响应已经关掉了，或者连接早就没了。
    }
  }
}
