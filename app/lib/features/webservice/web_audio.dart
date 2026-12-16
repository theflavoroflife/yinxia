// design.md §23.2「音频怎么取」：把一首曲子的字节按 Range 发给浏览器。
//
// 来源只有两种，由 App 侧的回调决定（WebService 的 AudioLookup）：
//   - 本地文件（本机音乐目录、离线缓存）：直接读文件；
//   - `http://127.0.0.1:<端口>/…`：§19.8.1 的本机媒体代理（远程音乐源 NAS /
//     网盘走它，Range 和鉴权它已经处理了），这里把状态码和几个头原样转过去。
// 字节原样转发，不转码。找不到曲目 404、文件不在了 410、上游读不到 502，这几种
// 的响应体是信封。
//
// 纯 Dart + dart:io。
import 'dart:convert';
import 'dart:io';

import 'package:yinxia/l10n/yx_l10n.dart';

import '../../core/core_client.dart' show CoreErrorCodes;
import 'web_envelope.dart';

/// 解析单区间的 `Range` 头（`bytes=a-b` / `bytes=a-` / `bytes=-n`），返回要发的
/// 闭区间。返回 null 表示这个头处理不了（写错了、多个区间）或者越界（起点不小于
/// 文件大小、终点小于起点、尾部为 0）——按规矩回 416。
({int start, int end})? parseRange(String header, int size) {
  final match = RegExp(r'^bytes=(\d*)-(\d*)$').firstMatch(header.trim());
  if (match == null || size == 0) return null;
  final first = match[1]!;
  final last = match[2]!;
  if (first.isEmpty) {
    final suffix = int.tryParse(last);
    if (suffix == null || suffix <= 0) return null;
    return (start: size < suffix ? 0 : size - suffix, end: size - 1);
  }
  final start = int.tryParse(first);
  final end = last.isEmpty ? size - 1 : int.tryParse(last);
  if (start == null || end == null || start >= size || end < start) return null;
  return (start: start, end: end > size - 1 ? size - 1 : end);
}

/// 按扩展名给音频的 Content-Type（design.md §23.2 第 3 条）。
String audioContentType(String path) => switch (_extension(path)) {
      'mp3' => 'audio/mpeg',
      'flac' => 'audio/flac',
      'm4a' || 'mp4' => 'audio/mp4',
      'ogg' => 'audio/ogg',
      'opus' => 'audio/opus',
      'wav' => 'audio/wav',
      'aac' => 'audio/aac',
      _ => 'application/octet-stream',
    };

String _extension(String path) {
  final name = path.split(RegExp(r'[\\/]')).last;
  final dot = name.lastIndexOf('.');
  return dot < 0 ? '' : name.substring(dot + 1).toLowerCase();
}

/// 处理 `GET|HEAD /api/audio/{id}`。[source] 是 App 侧找出来的音频位置（本地
/// 路径，或本机媒体代理的回环地址），null 表示库里没有这首（404）；[name] 只用
/// 在错误信息里。[upstream] 用来连本机媒体代理。
Future<void> serveAudio(
  HttpRequest request, {
  required String? source,
  required String name,
  required HttpClient upstream,
}) async {
  final response = request.response;
  if (source == null) {
    sendEnvelopeError(response, HttpStatus.notFound,
        code: CoreErrorCodes.notFound,
        message: yxTr('没有这首曲目：{name}', {'name': name}));
    await response.close();
    return;
  }
  final uri = Uri.tryParse(source);
  final isProxyUrl =
      uri != null && uri.scheme == 'http' && uri.host == '127.0.0.1';
  try {
    if (isProxyUrl) {
      await _serveProxy(request, uri, upstream);
    } else {
      await _serveFile(request, source);
    }
  } on Object {
    // 走到这里多半是响应发到一半出了错（文件读不出来、浏览器断开了）。状态码
    // 和头已经发出去，改不成错误响应了，只能把连接掐掉，让浏览器知道没收全。
    await _abort(response);
  }
}

Future<void> _serveFile(HttpRequest request, String path) async {
  final response = request.response;
  final int length;
  try {
    length = await File(path).length();
  } on FileSystemException {
    sendEnvelopeError(response, HttpStatus.gone,
        code: WebErrorCodes.gone,
        message: yxTr('文件已经不在了：{path}', {'path': path}));
    await response.close();
    return;
  }
  final ranges = request.headers[HttpHeaders.rangeHeader];
  final bounds = ranges != null && ranges.length == 1
      ? parseRange(ranges.single, length)
      : null;
  response.headers.set(HttpHeaders.acceptRangesHeader, 'bytes');
  if (ranges != null && bounds == null) {
    response.statusCode = HttpStatus.requestedRangeNotSatisfiable;
    response.headers.set(HttpHeaders.contentRangeHeader, 'bytes */$length');
    await response.close();
    return;
  }
  final start = bounds?.start ?? 0;
  final end = bounds?.end ?? length - 1;
  response.statusCode =
      bounds == null ? HttpStatus.ok : HttpStatus.partialContent;
  response.headers.set(HttpHeaders.contentTypeHeader, audioContentType(path));
  response.contentLength = length == 0 ? 0 : end - start + 1;
  if (bounds != null) {
    response.headers
        .set(HttpHeaders.contentRangeHeader, 'bytes $start-$end/$length');
  }
  if (request.method == 'HEAD' || length == 0) {
    await response.close();
    return;
  }
  await response.addStream(File(path).openRead(start, end + 1));
  await response.close();
}

Future<void> _serveProxy(
    HttpRequest request, Uri target, HttpClient client) async {
  final response = request.response;
  // 先把上游的响应等到手再写我们的头：连不上、超时这些都要回 502，头一发出去
  // 就改不了了。
  final HttpClientResponse upstream;
  try {
    final outgoing = await client.openUrl(request.method, target);
    final ranges = request.headers[HttpHeaders.rangeHeader];
    if (ranges != null && ranges.length == 1) {
      outgoing.headers.set(HttpHeaders.rangeHeader, ranges.single);
    }
    upstream = await outgoing.close();
  } on Object catch (error) {
    sendEnvelopeError(response, HttpStatus.badGateway,
        code: WebErrorCodes.badGateway,
        message: yxTr('上游读不到：{error}', {'error': error}));
    await response.close();
    return;
  }

  final status = upstream.statusCode;
  final upstreamLength = upstream.contentLength; // 不知道时是 -1
  response.statusCode = status;
  for (final name in const [
    HttpHeaders.acceptRangesHeader,
    HttpHeaders.contentRangeHeader,
    HttpHeaders.contentTypeHeader,
  ]) {
    final value = upstream.headers.value(name);
    if (value != null) response.headers.set(name, value);
  }
  // 上游出错：有响应体就原样转；没有的（本机媒体代理的 404 / 502）补一个信封，
  // 排查时看得懂。
  if (status >= 400 && upstreamLength == 0) {
    response.headers.contentType = ContentType.json;
    final (code, message) = switch (status) {
      HttpStatus.notFound => (CoreErrorCodes.notFound, yxTr('上游没有这首曲目')),
      HttpStatus.requestedRangeNotSatisfiable => (
          WebErrorCodes.badRequest,
          yxTr('Range 越界')
        ),
      _ => (WebErrorCodes.badGateway, yxTr('上游读不到')),
    };
    response.write(jsonEncode(<String, dynamic>{
      'ok': false,
      'error': <String, dynamic>{'code': code, 'message': message},
    }));
    await upstream.drain<void>();
    await response.close();
    return;
  }
  if (upstreamLength >= 0) response.contentLength = upstreamLength;
  if (request.method == 'HEAD' || upstreamLength == 0) {
    await upstream.drain<void>();
    await response.close();
    return;
  }
  await response.addStream(upstream);
  await response.close();
}

Future<void> _abort(HttpResponse response) async {
  try {
    (await response.detachSocket()).destroy();
  } on Object {
    // 响应已经关掉了，或者连接早就没了。
  }
}
