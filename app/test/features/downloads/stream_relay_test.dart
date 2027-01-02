// StreamRelay 本地回环中转单元测试：验证 Range / 206 透传与自定义请求头转发。
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:yinxia/features/downloads/stream_relay_io.dart';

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

  test('StreamRelay chunked mode fetches upstream in <=256KB Range slices',
      () async {
    final seenRanges = <String?>[];
    const totalLen = 600 * 1024;
    final data = List<int>.generate(totalLen, (i) => i & 0xFF);
    final upstream = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => upstream.close(force: true));
    upstream.listen((req) async {
      final range = req.headers.value(HttpHeaders.rangeHeader);
      seenRanges.add(range);
      if (range == null || range == 'bytes=0-') {
        req.response.statusCode = HttpStatus.forbidden;
        await req.response.close();
        return;
      }
      final parts = range.substring(6).split('-');
      final start = int.parse(parts[0]);
      final reqEnd = int.parse(parts[1]);
      final end = reqEnd >= totalLen ? totalLen - 1 : reqEnd;
      if (end - start + 1 > 256 * 1024) {
        req.response.statusCode = HttpStatus.forbidden;
        await req.response.close();
        return;
      }
      req.response.statusCode = HttpStatus.partialContent;
      req.response.headers.set(HttpHeaders.contentTypeHeader, 'audio/mp4');
      req.response.headers.set(
        HttpHeaders.contentRangeHeader,
        'bytes $start-$end/$totalLen',
      );
      req.response.contentLength = end - start + 1;
      req.response.add(data.sublist(start, end + 1));
      await req.response.close();
    });

    final relay = StreamRelay();
    addTearDown(relay.close);
    final localUrl = await relay.wrap(
      'http://127.0.0.1:${upstream.port}/yt.m4a',
      chunked: true,
    );

    final client = HttpClient();
    addTearDown(() => client.close(force: true));
    final req = await client.getUrl(Uri.parse(localUrl));
    final res = await req.close();
    final bytes = await res.fold<List<int>>([], (a, b) => a..addAll(b));

    expect(res.statusCode, HttpStatus.ok);
    expect(bytes.length, totalLen);
    expect(seenRanges.length, 3); // 256K + 256K + 88K
    expect(seenRanges.first, 'bytes=0-262143');
  });

  test('StreamRelay rebinds automatically after underlying server is closed',
      () async {
    final upstream = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => upstream.close(force: true));
    upstream.listen((req) async {
      req.response.statusCode = HttpStatus.ok;
      req.response.write('ok');
      await req.response.close();
    });

    final relay = StreamRelay();
    addTearDown(relay.close);
    final url1 = await relay.wrap('http://127.0.0.1:${upstream.port}/a.mp3');
    final oldServer = relay.debugActiveServer;
    expect(oldServer, isNotNull);
    await oldServer!.close(force: true);

    final url2 = await relay.wrap('http://127.0.0.1:${upstream.port}/b.mp3');
    expect(Uri.parse(url2).port, isNot(equals(Uri.parse(url1).port)));

    final client = HttpClient();
    addTearDown(() => client.close(force: true));
    final req = await client.getUrl(Uri.parse(url2));
    final res = await req.close();
    final body = await res.fold<List<int>>([], (a, b) => a..addAll(b));
    expect(res.statusCode, HttpStatus.ok);
    expect(String.fromCharCodes(body), 'ok');
  });
}
