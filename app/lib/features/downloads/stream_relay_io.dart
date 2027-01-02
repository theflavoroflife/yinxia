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
    required this.chunked,
    required this.headers,
  });

  final Uri uri;
  final bool useProxy;
  final bool chunked;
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

  /// 供单测模拟 iOS 系统直接关掉底层监听 socket。
  HttpServer? get debugActiveServer => _server;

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

  /// 确保本地回环中转正在监听：iOS 切后台/锁屏挂起后系统可能回收监听 socket，
  /// 且底层未必立即触发 onDone。复用旧端口前做一次本机 TCP 探活，连不上就立即重绑。
  Future<void> _ensureStarted() async {
    final existing = _server;
    if (existing != null) {
      var alive = false;
      try {
        alive = await _isAlive(existing.port);
      } on Object {
        alive = false;
      }
      if (alive) return;
      await _discardServer(existing);
    }
    await (_starting ??= () async {
      try {
        final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        _server = server;
        server.listen(
          (req) => unawaited(_handle(req)),
          onError: (_) {
            if (identical(_server, server)) _server = null;
          },
          onDone: () {
            if (identical(_server, server)) _server = null;
          },
        );
      } finally {
        _starting = null;
      }
    }());
  }

  Future<bool> _isAlive(int port) async {
    Socket? probe;
    try {
      probe = await Socket.connect(
        InternetAddress.loopbackIPv4,
        port,
        timeout: const Duration(milliseconds: 250),
      );
      return true;
    } on Object {
      return false;
    } finally {
      probe?.destroy();
    }
  }

  Future<void> _discardServer(HttpServer server) async {
    if (identical(_server, server)) _server = null;
    try {
      await server.close(force: true);
    } on Object {
      // 已被系统回收的 socket 关闭时忽略异常。
    }
  }

  String _nextToken() {
    final bytes = List<int>.generate(12, (_) => _rng.nextInt(256));
    return bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
  }

  /// 将远程音频直链包装为 `http://127.0.0.1:<port>/s/<token>`。
  /// [chunked] 为 true 时按 256 KB 分片向源站发起 Range 请求（YouTube
  /// `googlevideo.com` 对无 Range 或过大 Range 会直接返回 403）。
  Future<String> wrap(
    String url, {
    bool useProxy = false,
    bool chunked = false,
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
      chunked: chunked,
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
      final range = req.headers.value(HttpHeaders.rangeHeader);
      if (entry.chunked) {
        await _serveChunked(req, client, entry, range);
        return;
      }
      final upReq =
          await client.getUrl(entry.uri).timeout(const Duration(seconds: 15));
      entry.headers.forEach(upReq.headers.set);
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

  /// 按 256 KB 分片拉取源站音频并连续输出给 libmpv，避开 YouTube 403 限制。
  Future<void> _serveChunked(
    HttpRequest req,
    HttpClient client,
    _RelayEntry entry,
    String? rangeHeader,
  ) async {
    const chunkSize = 256 * 1024;
    var reqStart = 0;
    int? reqEnd;
    final hasRange = rangeHeader != null && rangeHeader.startsWith('bytes=');
    if (hasRange) {
      final parts = rangeHeader.substring(6).split('-');
      reqStart = int.tryParse(parts[0].trim()) ?? 0;
      if (parts.length > 1 && parts[1].trim().isNotEmpty) {
        reqEnd = int.tryParse(parts[1].trim());
      }
    }

    var pos = reqStart;
    var headersSent = false;
    int? total;
    var targetEnd = reqEnd;
    req.response.bufferOutput = false;

    while (true) {
      final end = targetEnd != null && (pos + chunkSize - 1) > targetEnd
          ? targetEnd
          : (pos + chunkSize - 1);
      final upReq =
          await client.getUrl(entry.uri).timeout(const Duration(seconds: 15));
      entry.headers.forEach(upReq.headers.set);
      upReq.headers.set(HttpHeaders.rangeHeader, 'bytes=$pos-$end');
      final upRes = await upReq.close().timeout(const Duration(seconds: 20));
      if (upRes.statusCode != HttpStatus.partialContent &&
          upRes.statusCode != HttpStatus.ok) {
        await upRes.drain<void>();
        if (!headersSent) {
          req.response.statusCode = upRes.statusCode;
          await req.response.close();
        }
        return;
      }

      if (!headersSent) {
        final cr = upRes.headers.value(HttpHeaders.contentRangeHeader);
        if (cr != null) {
          final slash = cr.lastIndexOf('/');
          if (slash >= 0) total = int.tryParse(cr.substring(slash + 1).trim());
        }
        if (total != null && (targetEnd == null || targetEnd >= total)) {
          targetEnd = total - 1;
        }
        final ct = upRes.headers.value(HttpHeaders.contentTypeHeader);
        if (ct != null && ct.isNotEmpty) {
          req.response.headers.set(HttpHeaders.contentTypeHeader, ct);
        }
        req.response.headers.set(HttpHeaders.acceptRangesHeader, 'bytes');
        if (hasRange && total != null && targetEnd != null) {
          req.response.statusCode = HttpStatus.partialContent;
          req.response.headers.set(
            HttpHeaders.contentRangeHeader,
            'bytes $reqStart-$targetEnd/$total',
          );
          req.response.contentLength = targetEnd - reqStart + 1;
        } else if (total != null) {
          req.response.statusCode = HttpStatus.ok;
          req.response.contentLength = total - reqStart;
        } else {
          req.response.statusCode = HttpStatus.ok;
        }
        headersSent = true;
      }

      var received = 0;
      await for (final chunk in upRes) {
        req.response.add(chunk);
        received += chunk.length;
      }
      if (received == 0) break;
      pos += received;
      if (targetEnd != null && pos > targetEnd) break;
      if (total != null && pos >= total) break;
    }
    await req.response.close();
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
