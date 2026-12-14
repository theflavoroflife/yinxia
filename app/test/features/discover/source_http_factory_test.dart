// createSourceHttpClient / closeSourceHttpClient（design.md §23.4）：经开关文件
// 拿到的是 dart:io 那一份——能真的发请求，连不上时翻译成 SourceHttpException；
// closeSourceHttpClient 只关它自己造的那种客户端，别的实现什么都不做。对着回环
// 地址上的一个 HttpServer 跑。
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:yinxia/features/discover/data/source_http.dart';
import 'package:yinxia/features/discover/data/source_http_factory.dart';

void main() {
  test('经开关文件拿到的客户端能发请求；close 对别的实现是空操作', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    server.listen((request) async {
      request.response.write('ok');
      await request.response.close();
    });
    final client = createSourceHttpClient();
    addTearDown(() => closeSourceHttpClient(client));

    final response =
        await client.get(Uri.parse('http://127.0.0.1:${server.port}/x'));
    expect(response.status, 200);
    expect(response.body, 'ok');

    // 用例里的假客户端（只实现 get）：close 不该对它抛。
    closeSourceHttpClient(_FakeClient());
  });

  test('连不上的地址报 SourceHttpException，不是没翻译的 SocketException', () async {
    // 先占一个端口再放掉：这个端口上一定没人听。
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final port = server.port;
    await server.close(force: true);
    final client = createSourceHttpClient();
    addTearDown(() => closeSourceHttpClient(client));

    await expectLater(
      client.get(Uri.parse('http://127.0.0.1:$port/')),
      throwsA(isA<SourceHttpException>()),
    );
  });
}

class _FakeClient implements SourceHttpClient {
  @override
  Future<SourceHttpResponse> get(Uri url,
          {Map<String, String>? headers}) async =>
      const SourceHttpResponse(status: 200, body: '');
}
