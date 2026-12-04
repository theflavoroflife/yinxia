// design.md §19.6：百度网盘设备码授权的轮询、取消和一次性 refresh_token。
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:yinxia/features/sources/baidu_auth.dart';
import 'package:yinxia/features/sources/build_secrets.dart';
import 'package:yinxia/features/sources/storage_provider.dart';

void main() {
  late HttpServer server;
  late List<String> userAgents;
  late List<Uri> requests;

  /// [replies] 按请求顺序逐个回；用完了回最后一个。
  Future<List<Map<String, String>>> run(
      List<Map<String, dynamic>> replies,
      Future<void> Function(BaiduAuth auth, List<Duration> waits)
          action) async {
    userAgents = [];
    requests = [];
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((request) async {
      userAgents.add(request.headers.value(HttpHeaders.userAgentHeader) ?? '');
      requests.add(request.uri);
      final reply = replies.length > 1 ? replies.removeAt(0) : replies.first;
      request.response.headers.contentType = ContentType.json;
      request.response.write(jsonEncode(reply));
      await request.response.close();
    });
    final waits = <Duration>[];
    final auth = BaiduAuth(
        const BaiduApp(appKey: 'key', secretKey: 'secret', appName: 'yinxia'),
        oauthEndpoint: Uri.parse('http://127.0.0.1:${server.port}/oauth/2.0'),
        delay: (duration) async => waits.add(duration));
    try {
      await action(auth, waits);
    } finally {
      await server.close(force: true);
    }
    return [for (final uri in requests) uri.queryParameters];
  }

  final deviceCode = {
    'device_code': 'dev-1',
    'user_code': 'ABCD1234',
    'verification_url': 'https://openapi.baidu.com/device',
    'qrcode_url': 'https://openapi.baidu.com/device/qrcode?code=ABCD1234',
    'expires_in': 300,
    'interval': 5,
  };
  final granted = {
    'expires_in': 2592000,
    'refresh_token': 'refresh-1',
    'access_token': 'access-1',
    'scope': 'basic netdisk',
  };

  test('设备码 → 轮询：等待中继续、slow_down 放慢、拿到令牌', () async {
    final queries = await run([
      deviceCode,
      {'error': 'authorization_pending'},
      {'error': 'slow_down'},
      granted,
    ], (auth, waits) async {
      final code = await auth.requestDeviceCode();
      expect(code.userCode, 'ABCD1234');
      expect(
          code.verificationUri.toString(), 'https://openapi.baidu.com/device');
      final session = await auth.waitForApproval(code);
      expect(session.accessToken, 'access-1');
      expect(session.refreshToken, 'refresh-1');
      expect(waits, [
        const Duration(seconds: 5),
        const Duration(seconds: 5),
        const Duration(seconds: 10)
      ]);
    });
    expect(queries[0]['response_type'], 'device_code');
    expect(queries[0]['client_id'], 'key');
    expect(queries[0]['scope'], 'basic,netdisk');
    expect(queries[1]['grant_type'], 'device_token');
    expect(queries[1]['code'], 'dev-1');
    expect(queries[1]['client_secret'], 'secret');
    expect(userAgents, everyElement('pan.baidu.com'));
  });

  test('用户拒绝 / 过期 / 应用配置不对各报各的，关掉对话框就不再轮询', () async {
    for (final (reply, expected) in [
      ({'error': 'authorization_declined'}, StorageErrorCode.authRequired),
      ({'error': 'expired_token'}, StorageErrorCode.authRequired),
      ({'error': 'invalid_client'}, StorageErrorCode.unsupported),
      ({'error': 'server_error'}, StorageErrorCode.protocol),
    ]) {
      final queries = await run([deviceCode, reply], (auth, waits) async {
        final code = await auth.requestDeviceCode();
        await expectLater(
            auth.waitForApproval(code),
            throwsA(isA<StorageException>()
                .having((error) => error.code, 'code', expected)));
      });
      expect(queries.length, 2);
    }
    var polls = 0;
    await run([
      deviceCode,
      {'error': 'authorization_pending'}
    ], (auth, waits) async {
      final code = await auth.requestDeviceCode();
      await expectLater(
          auth.waitForApproval(code, cancelled: () => polls++ > 0),
          throwsA(isA<StorageException>().having(
              (error) => error.code, 'code', StorageErrorCode.authRequired)));
    });
    // 第一轮还没到就取消（cancelled 第一次为 false → 轮询一次 → 第二轮取消）。
    expect(polls, 2);
  });

  test('refresh 换到新的 refresh_token；失败时报需要授权，不拿旧的重试', () async {
    final queries = await run([
      {
        'expires_in': 2592000,
        'refresh_token': 'refresh-2',
        'access_token': 'access-2'
      },
    ], (auth, waits) async {
      final session = await auth.refresh('refresh-1');
      expect(session.accessToken, 'access-2');
      expect(session.refreshToken, 'refresh-2');
    });
    expect(queries.single['grant_type'], 'refresh_token');
    expect(queries.single['refresh_token'], 'refresh-1');
    await run([
      {'error': 'invalid_grant', 'error_description': 'refresh token expired'},
    ], (auth, waits) async {
      await expectLater(
          auth.refresh('refresh-1'),
          throwsA(isA<StorageException>()
              .having(
                  (error) => error.code, 'code', StorageErrorCode.authRequired)
              .having((error) => error.message, 'message',
                  contains('invalid_grant'))));
    });
  });

  test('授权页只信 openapi.baidu.com；缺字段的授权码回 protocol', () async {
    final bad = Map<String, dynamic>.from(deviceCode)
      ..['verification_url'] = 'https://evil.example/device';
    await run([bad], (auth, waits) async {
      final code = await auth.requestDeviceCode();
      expect(code.verificationUri.host, 'openapi.baidu.com');
    });
    await run([
      {'device_code': 'dev-1'},
    ], (auth, waits) async {
      await expectLater(
          auth.requestDeviceCode(),
          throwsA(isA<StorageException>().having(
              (error) => error.code, 'code', StorageErrorCode.protocol)));
    });
  });
}
