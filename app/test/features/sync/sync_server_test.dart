// HttpSyncServer（design.md §17.2 的四条路由）：对着一个 dart:io 起的本地
// 假 yinxiad 测 URL 拼接、Bearer 头、查询参数、错误码翻译。纯 dart:io，真异步
// IO 随便用（这里不是 testWidgets）。
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:yinxia/features/sync/data/sync_server.dart';

void main() {
  late HttpServer http;
  late HttpSyncServer server;
  final seen = <String>[];
  Map<String, dynamic>? overrideResponse;

  setUp(() async {
    http = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    seen.clear();
    overrideResponse = null;
    http.listen((req) async {
      seen.add('${req.method} ${req.uri.path} ${req.uri.query} '
          '${req.headers.value(HttpHeaders.authorizationHeader)}');
      var body = <String, dynamic>{};
      if (req.method == 'POST') {
        body = (jsonDecode(await utf8.decoder.bind(req).join()) as Map)
            .cast<String, dynamic>();
      }
      Map<String, dynamic> res;
      var status = 200;
      switch (req.uri.path) {
        case '/api/v1/health':
          res = {'status': 'ok'};
        case '/api/v1/pair/confirm':
          if (body['code'] != '654321') {
            status = 403;
            res = {'error': '配对码不对或已过期'};
          } else {
            res = {'token': 'tok-${body['deviceName']}'};
          }
        case '/api/v1/sync/pull':
          if (req.headers.value(HttpHeaders.authorizationHeader) !=
              'Bearer tok-me') {
            status = 401;
            res = {'error': 'unauthorized'};
          } else {
            res = {
              'changes': [
                {
                  'seq': int.parse(req.uri.queryParameters['cursor']!) + 1,
                  'entity': 'playlists',
                  'entityId': 'p1',
                  'op': 'upsert',
                  'rev': 0,
                  'updatedAt': 1,
                  'deviceId': 'dev-x',
                  'payload': {'name': 'N'},
                }
              ],
              'nextSeq': 9,
              'latestSeq': 12,
            };
          }
        case '/api/v1/sync/push':
          res = {
            'applied': (body['changes'] as List).length,
            'stale': 0,
            'duplicate': 0,
            'unresolved': 0,
            'failed': 0,
            'results': <Object>[],
          };
        default:
          status = 404;
          res = {'error': 'not found'};
      }
      req.response
        ..statusCode = status
        ..headers.set(HttpHeaders.contentTypeHeader, 'application/json')
        ..add(utf8.encode(jsonEncode(overrideResponse ?? res)));
      await req.response.close();
    });
    server = HttpSyncServer(
      baseUrl: 'http://127.0.0.1:${http.port}/',
      token: 'tok-me',
    );
  });

  tearDown(() async {
    server.close();
    await http.close(force: true);
  });

  test('health / pair / pull / push：路径、头、参数和返回值都对上', () async {
    await server.checkHealth();

    final pairNoToken =
        HttpSyncServer(baseUrl: 'http://127.0.0.1:${http.port}');
    addTearDown(pairNoToken.close);
    final r = await pairNoToken.pair('654321', '客厅的电脑');
    expect(r.token, 'tok-客厅的电脑');
    await expectLater(
      () => pairNoToken.pair('000000', 'x'),
      throwsA(isA<SyncServerException>()
          .having((e) => e.code, 'code', 403)
          .having((e) => e.message, 'message', '配对码不对或已过期')),
    );

    final page = await server.pull(3, excludeDevice: 'dev-me');
    expect(page.nextSeq, 9);
    expect(page.latestSeq, 12);
    expect(page.changes.single['seq'], 4);

    final rep = await server.push([
      {'entity': 'favorites'},
      {'entity': 'playlists'},
    ]);
    expect(rep.applied, 2);

    expect(seen, [
      'GET /api/v1/health  null',
      'POST /api/v1/pair/confirm  null',
      'POST /api/v1/pair/confirm  null',
      'GET /api/v1/sync/pull cursor=3&limit=500&excludeDevice=dev-me Bearer tok-me',
      'POST /api/v1/sync/push  Bearer tok-me',
    ]);
  });

  test('401 翻成带状态码的异常；连不上是 code 0', () async {
    final noToken = HttpSyncServer(baseUrl: 'http://127.0.0.1:${http.port}');
    addTearDown(noToken.close);
    await expectLater(
      noToken.pull(0),
      throwsA(isA<SyncServerException>().having((e) => e.code, 'code', 401)),
    );
    final dead = HttpSyncServer(baseUrl: 'http://127.0.0.1:1');
    addTearDown(dead.close);
    await expectLater(
      dead.checkHealth(),
      throwsA(isA<SyncServerException>()
          .having((e) => e.code, 'code', 0)
          .having((e) => e.message, 'message', contains('连不上'))),
    );
  });

  test('HTTP 200 缺少必要字段时报告协议错误', () async {
    overrideResponse = {
      'changes': [null],
      'nextSeq': 0,
      'latestSeq': 2
    };
    await expectLater(server.pull(0), throwsA(isA<SyncServerException>()));
    overrideResponse = {'applied': 1};
    await expectLater(server.push([{}]), throwsA(isA<SyncServerException>()));
  });

  // 指纹（requirements §8.6）：格式和归一化都是纯函数。握手那条路要真证书，
  // dart:io 造不出来，由 server/tests/test_yinxiad.cpp 在 CI 上验服务端。
  test('formatFingerprint：空输入的 SHA-256，冒号分隔大写', () {
    // sha256("") = e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855
    expect(formatFingerprint(const []), startsWith('E3:B0:C4:42'));
    expect(formatFingerprint(const []).length, 32 * 3 - 1);
  });

  test('normalizeFingerprint：大小写 / 冒号 / 空白都不影响比对', () {
    const a = 'E3:B0:C4:42';
    expect(normalizeFingerprint(a), normalizeFingerprint('e3b0c442'));
    expect(normalizeFingerprint(' e3 b0 c4 42 '), normalizeFingerprint(a));
    expect(normalizeFingerprint(''), isEmpty);
  });
}
