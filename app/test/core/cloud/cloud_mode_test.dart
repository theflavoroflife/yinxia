import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:yinxia/core/cloud/cloud_mode.dart';

void main() {
  test('normalizeWorkerBaseUri 校验并清理 Worker 地址', () {
    expect(
      normalizeWorkerBaseUri('https://yinxia-oauth.foo.workers.dev/'),
      Uri.parse('https://yinxia-oauth.foo.workers.dev'),
    );
    expect(
      normalizeWorkerBaseUri('  https://auth.example.com/sub/?a=1#h  '),
      Uri.parse('https://auth.example.com/sub'),
    );
    expect(
      normalizeWorkerBaseUri('http://localhost:8787/'),
      Uri.parse('http://localhost:8787'),
    );
    expect(normalizeWorkerBaseUri('http://evil.example.com'), isNull);
    expect(normalizeWorkerBaseUri('not-a-url'), isNull);
    expect(normalizeWorkerBaseUri(''), isNull);
  });

  test('buildWorkerLoginUri 去掉原 fragment 并拼出 /oauth/login', () {
    final base = Uri.parse('https://yinxia-oauth.foo.workers.dev');
    final login = buildWorkerLoginUri(
      base,
      returnTo: Uri.parse('https://theflavoroflife.github.io/yinxia/#old'),
      state: 'abc123',
    );
    expect(login.scheme, 'https');
    expect(login.host, 'yinxia-oauth.foo.workers.dev');
    expect(login.path, '/oauth/login');
    expect(
      login.queryParameters['return_to'],
      'https://theflavoroflife.github.io/yinxia/',
    );
    expect(login.queryParameters['state'], 'abc123');
  });

  test('parseWorkerAuthFragment 解析成功与错误回调', () {
    expect(parseWorkerAuthFragment(''), isNull);
    expect(parseWorkerAuthFragment('#unrelated'), isNull);

    final encoded = base64Url
        .encode(utf8.encode(jsonEncode({
          'state': 'st-1',
          'access_token': 'ya29.tok',
          'expires_in': 3500,
          'ticket': 'v1.iv.ct',
        })))
        .replaceAll('=', '');
    final ok = parseWorkerAuthFragment('#yinxia_auth=$encoded');
    expect(ok, isNotNull);
    expect(ok!.isError, isFalse);
    expect(ok.state, 'st-1');
    expect(ok.accessToken, 'ya29.tok');
    expect(ok.expiresInSec, 3500);
    expect(ok.refreshTicket, 'v1.iv.ct');

    final err = parseWorkerAuthFragment(
      '#yinxia_auth_error=${Uri.encodeComponent('Google 授权取消')}',
    );
    expect(err, isNotNull);
    expect(err!.isError, isTrue);
    expect(err.error, 'Google 授权取消');

    final bad = parseWorkerAuthFragment('#yinxia_auth=%%%not-base64%%%');
    expect(bad, isNotNull);
    expect(bad!.isError, isTrue);
  });

  test('buildWorkerHealthUri 与 isWorkerHealthResponseOk 正确判定 Worker 健康响应', () {
    expect(
      buildWorkerHealthUri(Uri.parse('https://yinxia-oauth.foo.workers.dev')),
      Uri.parse('https://yinxia-oauth.foo.workers.dev/health'),
    );
    expect(
      buildWorkerHealthUri(Uri.parse('https://auth.example.com/sub')),
      Uri.parse('https://auth.example.com/sub/health'),
    );
    expect(
      isWorkerHealthResponseOk(
          200, '{"ok":true,"service":"yinxia-oauth-worker"}'),
      isTrue,
    );
    expect(isWorkerHealthResponseOk(200, '{"ok":false}'), isFalse);
    expect(isWorkerHealthResponseOk(200, '<html>proxy block page</html>'),
        isFalse);
    expect(isWorkerHealthResponseOk(502, '{"ok":true}'), isFalse);
  });
}
