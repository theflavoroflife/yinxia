// 用例里的 WebTransport：用 dart:io 连真的 WebService。网页上那一份用
// package:web（design.md §23.8 第 6 步），这里只为了在原生端把 WebCoreClient
// 的协议逻辑对着真服务跑一遍。
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:yinxia/core/web/web_core_client.dart';

class IoWebTransport implements WebTransport {
  IoWebTransport({this.cookie, this.bearer});

  /// 浏览器靠 HttpOnly 的 cookie 带会话；这里手动带着（HttpClient 不自己存）。
  String? cookie;
  final String? bearer;
  final HttpClient _client = HttpClient()..autoUncompress = false;

  /// 每连上一次事件流发一个 null：响应头到了 = 服务端已经订上核心的事件，
  /// 用例等它再去做想被看见的事。
  final StreamController<void> connected = StreamController<void>.broadcast();

  @override
  Future<WebHttpResponse> request(
    String method,
    Uri uri, {
    Map<String, String> headers = const <String, String>{},
    String? body,
  }) async {
    final request = await _client.openUrl(method, uri);
    headers.forEach(request.headers.set);
    if (cookie != null) request.headers.set(HttpHeaders.cookieHeader, cookie!);
    if (bearer != null) {
      request.headers.set(HttpHeaders.authorizationHeader, 'Bearer $bearer');
    }
    if (body != null) {
      request.headers.contentType = ContentType.json;
      request.contentLength = utf8.encode(body).length;
      request.write(body);
    }
    final response = await request.close();
    final setCookie = response.headers.value(HttpHeaders.setCookieHeader);
    if (setCookie != null) {
      final cleared = setCookie.contains('Max-Age=0');
      cookie = cleared ? null : setCookie.split(';').first;
    }
    final text = await utf8.decoder.bind(response).join();
    return WebHttpResponse(response.statusCode, text);
  }

  @override
  Stream<WebStreamEvent> events(Uri uri) async* {
    final request = await _client.openUrl('GET', uri);
    if (cookie != null) request.headers.set(HttpHeaders.cookieHeader, cookie!);
    request.headers.set(HttpHeaders.acceptHeader, 'text/event-stream');
    final response = await request.close();
    if (response.statusCode != 200) {
      await response.drain<void>();
      throw HttpException('事件流回了 HTTP ${response.statusCode}');
    }
    connected.add(null);
    yield const WebStreamConnected();
    // SSE：`data:` 一行接一个空行是一条事件；以 `:` 开头的是注释。
    var data = <String>[];
    await for (final line
        in utf8.decoder.bind(response).transform(const LineSplitter())) {
      if (line.isEmpty) {
        if (data.isNotEmpty) {
          yield WebStreamData(data.join('\n'));
          data = <String>[];
        }
        continue;
      }
      if (line.startsWith('data:')) {
        data.add(line.substring(5).replaceFirst(RegExp(r'^ '), ''));
      }
    }
  }

  void close() {
    _client.close(force: true);
    connected.close();
  }
}
