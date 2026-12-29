// QqMusicHttpTransport 文本响应解压回归测试：确保 storageHttpClient(autoUncompress=false)
// 面对 gzip / deflate 响应时仍能正确解出 UTF-8 JSON（防止聚合搜索与 QQ 搜索静默返回空）。
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:yinxia/features/downloads/qq_music_http_io.dart';
import 'package:yinxia/features/sources/http_factory.dart';

void main() {
  test('get/post 在 autoUncompress=false 下正确解压 gzip 与 deflate', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));

    server.listen((req) async {
      final path = req.uri.path;
      final payload = utf8.encode('{"ok":true,"title":"稻香"}');
      if (path == '/gzip-header') {
        req.response.headers.set(HttpHeaders.contentEncodingHeader, 'gzip');
        req.response.add(gzip.encode(payload));
      } else if (path == '/gzip-sniff') {
        // 没有 Content-Encoding 头，但字节流本身是 gzip（魔数 1f 8b）。
        req.response.add(gzip.encode(payload));
      } else if (path == '/deflate') {
        req.response.headers.set(HttpHeaders.contentEncodingHeader, 'deflate');
        req.response.add(zlib.encode(payload));
      } else {
        req.response.add(payload);
      }
      await req.response.close();
    });

    final transport = QqMusicHttpTransport(client: storageHttpClient());
    addTearDown(transport.close);
    final base = 'http://${server.address.address}:${server.port}';

    for (final path in const [
      '/gzip-header',
      '/gzip-sniff',
      '/deflate',
      '/plain',
    ]) {
      final r = await transport.get(Uri.parse('$base$path'), const {});
      expect(r.statusCode, 200, reason: path);
      expect(jsonDecode(r.body), {'ok': true, 'title': '稻香'}, reason: path);
    }

    final postResp = await transport.post(
      Uri.parse('$base/gzip-header'),
      const {'Content-Type': 'application/json'},
      '{"q":"稻香"}',
    );
    expect(postResp.statusCode, 200);
    expect(jsonDecode(postResp.body), {'ok': true, 'title': '稻香'});
  });
}
