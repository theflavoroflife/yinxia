// design.md §19.8：只向本机播放器暴露随机令牌和曲目 ID。
import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'storage_provider.dart';

typedef RemoteMedia = ({RemoteEntry file, StorageProvider provider});

class MediaProxy {
  MediaProxy(this._lookup);
  final Future<RemoteMedia?> Function(String) _lookup;
  final String _secret = List.generate(16, (_) => Random.secure().nextInt(256))
      .map((byte) => byte.toRadixString(16).padLeft(2, '0'))
      .join();
  Future<HttpServer>? _server;
  final _streams = <Socket>{};

  Future<String> urlFor(String trackId) async {
    final server = await (_server ??= _start());
    return Uri(
        scheme: 'http',
        host: '127.0.0.1',
        port: server.port,
        pathSegments: [_secret, 't', trackId]).toString();
  }

  Future<HttpServer> _start() async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((request) => unawaited(_serve(request)));
    return server;
  }

  Future<void> close() async {
    final server = await _server;
    await server?.close(force: true);
    for (final socket in _streams) {
      socket.destroy();
    }
  }

  Future<void> _serve(HttpRequest request) async {
    final response = request.response;
    final parts = request.uri.pathSegments;
    if (parts.length != 3 || parts.first != _secret || parts[1] != 't') {
      response.statusCode = HttpStatus.notFound;
      await response.close();
      return;
    }
    if (request.method != 'HEAD' && request.method != 'GET') {
      response.statusCode = HttpStatus.methodNotAllowed;
      response.headers.set('allow', 'GET, HEAD');
      await response.close();
      return;
    }
    StreamIterator<List<int>>? stream;
    Socket? socket;
    try {
      final media = await _lookup(parts.last);
      if (media == null) {
        response.statusCode = HttpStatus.notFound;
        return;
      }
      final file = media.file;
      final rangeHeaders = request.headers[HttpHeaders.rangeHeader];
      final bounds = rangeHeaders?.length == 1
          ? _bounds(rangeHeaders!.single, file.size)
          : null;
      response.headers.set(HttpHeaders.acceptRangesHeader, 'bytes');
      if (rangeHeaders != null && bounds == null) {
        response.statusCode = HttpStatus.requestedRangeNotSatisfiable;
        response.headers
            .set(HttpHeaders.contentRangeHeader, 'bytes */${file.size}');
        return;
      }
      final body = request.method == 'HEAD' || file.size == 0
          ? null
          : await media.provider
              .openRead(file, start: bounds?.start, endInclusive: bounds?.end);
      response.headers.set(
          HttpHeaders.contentTypeHeader, body?.contentType ?? _mime(file.name));
      response.contentLength =
          bounds == null ? file.size : bounds.end - bounds.start + 1;
      if (bounds != null) {
        response.statusCode = HttpStatus.partialContent;
        response.headers.set(HttpHeaders.contentRangeHeader,
            'bytes ${bounds.start}-${bounds.end}/${file.size}');
      }
      if (body != null) {
        final input = stream = StreamIterator(body.stream);
        if (!await input.moveNext()) throw StateError('上游没有返回音频数据');
        // dart:io 的 HttpServer 在响应期间暂停读请求。接管 Socket 后，
        // 即使远端暂时没发数据也能收到播放器断开，及时取消上游。
        response.persistentConnection = false;
        final output = socket = await response.detachSocket();
        _streams.add(output);
        void cancel() => unawaited(input.cancel().catchError((Object _) {}));
        output.listen((_) {}, onError: (Object _) => cancel(), onDone: cancel);
        do {
          output.add(input.current);
          await output.flush();
        } while (await input.moveNext());
        await output.close();
      }
    } on Object {
      if (socket == null) {
        response.statusCode = HttpStatus.badGateway;
        response.headers.removeAll(HttpHeaders.contentRangeHeader);
        response.contentLength = 0;
      }
    } finally {
      try {
        await stream?.cancel();
        if (socket == null) await response.close();
      } on Object {
        // 播放器换曲或拖动进度，旧连接可以提前断开。
      }
      if (socket != null) {
        _streams.remove(socket);
        socket.destroy();
      }
    }
  }

  static ({int start, int end})? _bounds(String range, int size) {
    final match = RegExp(r'^bytes=(\d*)-(\d*)$').firstMatch(range);
    if (match == null || size == 0) return null;
    final first = match[1]!;
    final last = match[2]!;
    if (first.isEmpty) {
      final suffix = int.tryParse(last);
      if (suffix == null || suffix <= 0) return null;
      return (start: max(0, size - suffix), end: size - 1);
    }
    final start = int.tryParse(first);
    final end = last.isEmpty ? size - 1 : int.tryParse(last);
    if (start == null || end == null || start >= size || end < start) {
      return null;
    }
    return (start: start, end: min(end, size - 1));
  }

  static String _mime(String name) =>
      switch (name.toLowerCase().split('.').last) {
        'flac' => 'audio/flac',
        'mp3' => 'audio/mpeg',
        'm4a' || 'mp4' => 'audio/mp4',
        'wav' => 'audio/wav',
        'ogg' || 'opus' => 'audio/ogg',
        _ => 'application/octet-stream',
      };
}
