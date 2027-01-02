// 在线流媒体本地回环中转（Windows / Android / iOS）：
// 1. 让 libmpv 无需自己配代理即可经由应用/系统代理播放 YouTube Music（googlevideo.com）；
// 2. 为 Bilibili（bilivideo.com）自动补上 Referer / User-Agent 请求头；
// 3. 完整透传 HTTP Range / 206 Partial Content，支持进度条拖动。
library;

import 'dart:async';
import 'dart:io';
import 'dart:math';

import '../../core/net/proxy.dart';
import '../../platform/system_proxy.dart' show readSystemProxy;
import '../sources/http_factory.dart';

class _RelayEntry {
  const _RelayEntry({
    required this.uri,
    required this.useProxy,
    required this.headers,
  });

  final Uri uri;
  final bool useProxy;
  final Map<String, String> headers;
}

class StreamRelay {
  StreamRelay({ProxySettings Function()? proxySettings})
      : _proxySettings = proxySettings ?? (() => const ProxySettings());

  final ProxySettings Function() _proxySettings;
  final _entries = <String, _RelayEntry>{};
  final _rng = Random.secure();

  HttpServer? _server;
  HttpClient? _directClient;
  HttpClient? _proxiedClient;
  Future<void>? _starting;

  HttpClient _clientFor(bool useProxy) {
    if (useProxy) {
      final rules = ProxyRules(
        settings: _proxySettings,
        system: readSystemProxy,
      );
      return _proxiedClient ??= storageHttpClient(findProxy: rules.findProxy);
    }
    return _directClient ??= storageHttpClient();
  }

  Future<void> _ensureStarted() async {
    if (_server != null) return;
    await (_starting ??= () async {
      try {
        final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        server.listen(_handle);
        _server = server;
      } finally {
        _starting = null;
      }
    }());
  }

  String _nextToken() {
    final bytes = List<int>.generate(12, (_) => _rng.nextInt(256));
    return bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
  }

  /// 将远程音频直链包装为 `http://127.0.0.1:<port>/s/<token>`。
  Future<String> wrap(
    String url, {
    bool useProxy = false,
    Map<String, String> headers = const {},
  }) async {
    await _ensureStarted();
    final port = _server!.port;
    final token = _nextToken();
    // 最多保留最近 64 条映射，避免长时间使用内存累积。
    if (_entries.length >= 64) {
      _entries.remove(_entries.keys.first);
    }
    _entries[token] = _RelayEntry(
      uri: Uri.parse(url),
      useProxy: useProxy,
      headers: headers,
    );
    return 'http://127.0.0.1:$port/s/$token';
  }

  Future<void> _handle(HttpRequest req) async {
    final segs = req.uri.pathSegments;
    if (segs.length != 2 || segs[0] != 's') {
      req.response.statusCode = HttpStatus.notFound;
      await req.response.close();
      return;
    }
    final entry = _entries[segs[1]];
    if (entry == null) {
      req.response.statusCode = HttpStatus.notFound;
      await req.response.close();
      return;
    }

    try {
      final client = _clientFor(entry.useProxy);
      final upReq =
          await client.getUrl(entry.uri).timeout(const Duration(seconds: 15));
      entry.headers.forEach(upReq.headers.set);
      final range = req.headers.value(HttpHeaders.rangeHeader);
      if (range != null && range.isNotEmpty) {
        upReq.headers.set(HttpHeaders.rangeHeader, range);
      }
      final upRes = await upReq.close().timeout(const Duration(seconds: 20));
      req.response.statusCode = upRes.statusCode;
      for (final name in const [
        HttpHeaders.contentTypeHeader,
        HttpHeaders.contentLengthHeader,
        HttpHeaders.contentRangeHeader,
        HttpHeaders.acceptRangesHeader,
      ]) {
        final v = upRes.headers.value(name);
        if (v != null && v.isNotEmpty) {
          req.response.headers.set(name, v);
        }
      }
      req.response.bufferOutput = false;
      await upRes.pipe(req.response);
    } on Object {
      try {
        req.response.statusCode = HttpStatus.badGateway;
        await req.response.close();
      } on Object {
        // 客户端已断开时忽略。
      }
    }
  }

  Future<void> close() async {
    _entries.clear();
    final server = _server;
    _server = null;
    if (server != null) await server.close(force: true);
    _directClient?.close(force: true);
    _proxiedClient?.close(force: true);
    _directClient = null;
    _proxiedClient = null;
  }
}
