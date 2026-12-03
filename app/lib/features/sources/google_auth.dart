// design.md §19.6：桌面 Google OAuth，使用系统浏览器、回环地址和 PKCE。
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:crypto/crypto.dart';

import 'http_factory.dart';
import 'storage_provider.dart';

typedef GoogleClient = ({String id, String secret});
typedef GoogleSession = ({
  String accessToken,
  String refreshToken,
  DateTime expires
});

GoogleClient googleDesktopClient(String json) {
  final document = jsonDecode(json);
  final installed = document is Map ? document['installed'] : null;
  final id = installed is Map ? installed['client_id'] : null;
  final secret = installed is Map ? installed['client_secret'] : null;
  if (id is! String ||
      !id.endsWith('.apps.googleusercontent.com') ||
      secret is! String ||
      secret.isEmpty) {
    throw const FormatException('请选择 Google Cloud 的桌面应用 OAuth JSON');
  }
  return (id: id, secret: secret);
}

class GoogleDesktopAuth {
  GoogleDesktopAuth(this.client, {Uri? tokenEndpoint})
      : _tokenEndpoint =
            tokenEndpoint ?? Uri.https('oauth2.googleapis.com', '/token');
  final GoogleClient client;
  final Uri _tokenEndpoint;

  static String _base64(List<int> data) =>
      base64Url.encode(data).replaceAll('=', '');

  static String _random() {
    final random = Random.secure();
    return _base64(List.generate(32, (_) => random.nextInt(256)));
  }

  Future<GoogleSession> authorize(Future<void> Function(Uri) openBrowser,
      {String? loginHint}) async {
    final HttpServer server;
    try {
      server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    } on SocketException {
      throw const StorageException(
          StorageErrorCode.offline, '无法打开本机 Google 授权回调端口');
    }
    final redirect = 'http://127.0.0.1:${server.port}/callback';
    final verifier = _random();
    final state = _random();
    final result = Completer<String>();
    final requests = server.listen((request) async {
      final query = request.uri.queryParameters;
      final valid = request.method == 'GET' &&
          request.uri.path == '/callback' &&
          query['state'] == state;
      final code = query['code'];
      request.response.statusCode = valid ? 200 : 400;
      request.response.headers.set('Cache-Control', 'no-store');
      request.response.headers.contentType = ContentType.text;
      request.response.write(valid && code != null
          ? 'Return to Yinxia to finish connecting.'
          : 'Google Drive authorization was not completed.');
      await request.response.close();
      if (!valid || result.isCompleted) return;
      if (code == null || code.isEmpty) {
        result.completeError(const StorageException(
            StorageErrorCode.authRequired, 'Google 授权未完成'));
      } else {
        result.complete(code);
      }
    });
    try {
      final code = await Future.wait<Object>([
        result.future.timeout(const Duration(minutes: 3), onTimeout: () {
          throw const StorageException(
              StorageErrorCode.authRequired, 'Google 登录已超时');
        }),
        Future.sync(() =>
            openBrowser(Uri.https('accounts.google.com', '/o/oauth2/v2/auth', {
              'client_id': client.id,
              'redirect_uri': redirect,
              'response_type': 'code',
              'scope': 'https://www.googleapis.com/auth/drive.readonly',
              'access_type': 'offline',
              'prompt': 'consent',
              'state': state,
              'code_challenge':
                  _base64(sha256.convert(ascii.encode(verifier)).bytes),
              'code_challenge_method': 'S256',
              if (loginHint != null) 'login_hint': loginHint,
            }))).then<Object>((_) => true),
      ], eagerError: true);
      return await _exchange({
        'grant_type': 'authorization_code',
        'code': code.first as String,
        'redirect_uri': redirect,
        'code_verifier': verifier,
      });
    } finally {
      await requests.cancel();
      await server.close(force: true);
    }
  }

  Future<GoogleSession> refresh(String refreshToken) => _exchange({
        'grant_type': 'refresh_token',
        'refresh_token': refreshToken,
      });

  Future<GoogleSession> _exchange(Map<String, String> fields) async {
    // 令牌接口返回 JSON，可以解压。音频区间读取需要保留原字节，仍由存储层控制。
    final http =
        storageHttpClient(findProxy: HttpClient.findProxyFromEnvironment)
          ..autoUncompress = true;
    const timeout = Duration(seconds: 20);
    try {
      final request = await http.postUrl(_tokenEndpoint).timeout(timeout);
      request.followRedirects = false;
      request.headers.contentType =
          ContentType('application', 'x-www-form-urlencoded');
      final form = utf8.encode(Uri(queryParameters: {
        ...fields,
        'client_id': client.id,
        'client_secret': client.secret,
      }).query);
      request.contentLength = form.length;
      request.add(form);
      final response = await request.close().timeout(timeout);
      final body =
          await response.transform(utf8.decoder).join().timeout(timeout);
      if (response.statusCode != 200) {
        // 只显示已知错误名，响应正文可能包含账号信息。
        String? reason;
        try {
          final error = jsonDecode(body);
          final code = error is Map ? error['error'] : null;
          if (const {
            'invalid_grant',
            'invalid_client',
            'unauthorized_client',
            'invalid_request',
            'access_denied'
          }.contains(code)) {
            reason = code as String;
          }
        } on FormatException {
          // 代理可能返回 HTML，保留 HTTP 状态码。
        }
        throw StorageException(
            response.statusCode < 500
                ? StorageErrorCode.authRequired
                : StorageErrorCode.offline,
            'Google 令牌请求失败（HTTP ${response.statusCode}${reason == null ? '' : '，$reason'}）');
      }
      final json = jsonDecode(body) as Map<String, dynamic>;
      final accessToken = json['access_token'] as String?;
      final refreshToken =
          json['refresh_token'] as String? ?? fields['refresh_token'];
      final expires = json['expires_in'] as int?;
      if (accessToken == null ||
          accessToken.isEmpty ||
          refreshToken == null ||
          refreshToken.isEmpty ||
          expires == null ||
          expires <= 0) {
        throw const StorageException(
            StorageErrorCode.protocol, 'Google 返回的令牌不完整');
      }
      return (
        accessToken: accessToken,
        refreshToken: refreshToken,
        expires: DateTime.now().add(Duration(seconds: expires))
      );
    } on SocketException {
      throw const StorageException(
          StorageErrorCode.offline, '无法连接 Google 授权服务');
    } on HandshakeException {
      throw const StorageException(
          StorageErrorCode.offline, '无法验证 Google 授权服务的 HTTPS 连接');
    } on HttpException {
      throw const StorageException(
          StorageErrorCode.protocol, 'Google 授权服务的 HTTP 连接中断');
    } on FormatException {
      throw const StorageException(
          StorageErrorCode.protocol, 'Google 授权服务返回了无法读取的响应');
    } on TimeoutException {
      throw const StorageException(
          StorageErrorCode.offline, '连接 Google 授权服务超时');
    } finally {
      http.close(force: true);
    }
  }
}
