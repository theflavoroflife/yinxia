// StreamRelay 本地回环中转单元测试：验证 Range / 206 透传与自定义请求头转发。
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:yinxia/features/downloads/stream_relay.dart';

void main() {
  test('StreamRelay forwards custom headers and HTTP Range 206 responses',
      () async {
    String? seenReferer;
    String? seenRange;
    final data = List<int>.generate(64, (i) => i);
    final upstream = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => upstream.close(force: true));
    upstream.listen((req) async {
      seenReferer = req.headers.value('referer');
      seenRange = req.headers.value(HttpHeaders.rangeHeader);
      req.response.statusCode = HttpStatus.partialContent;
      req.response.headers.set(HttpHeaders.contentTypeHeader, 'audio/mp4');
      req.response.headers
          .set(HttpHeaders.contentRangeHeader, 'bytes 10-19/64');
      req.response.contentLength = 10;
      req.response.add(data.sublist(10, 20));
      await req.response.close();
    });

    final relay = StreamRelay();
    addTearDown(relay.close);
    final localUrl = await relay.wrap(
      'http://127.0.0.1:${upstream.port}/audio.m4a',
      headers: const {'Referer': 'https://www.bilibili.com/'},
    );

    final client = HttpClient();
    addTearDown(() => client.close(force: true));
    final req = await client.getUrl(Uri.parse(localUrl));
    req.headers.set(HttpHeaders.rangeHeader, 'bytes=10-19');
    final res = await req.close();
    final bytes = await res.fold<List<int>>([], (a, b) => a..addAll(b));

    expect(res.statusCode, HttpStatus.partialContent);
    expect(res.headers.contentType?.mimeType, 'audio/mp4');
    expect(seenReferer, 'https://www.bilibili.com/');
    expect(seenRange, 'bytes=10-19');
    expect(bytes, data.sublist(10, 20));
  });
}
