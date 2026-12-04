// design.md §19.6：Google 授权的两个平台实现。桌面上是 GoogleDesktopAuth：
// 系统浏览器、回环地址和 PKCE，拿 refresh token。Android 上是 GooglePlayAuth：
// 访问令牌由 Google Play 服务的 AuthorizationClient 发（通道
// yinxia/google_auth → GoogleAuthBridge.kt），没有 refresh token，过期后再要。
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:flutter/services.dart';

import 'http_factory.dart';
import 'storage_provider.dart';

typedef GoogleClient = ({String id, String secret});
typedef GoogleSession = ({
  String accessToken,
  String refreshToken,
  DateTime expires
});

/// Google Play 服务签发的访问令牌：只有 accessToken，没有 refresh token，
/// 过期后再找系统要（design.md §19.6）。
typedef GoogleAccessToken = ({String accessToken, DateTime expires});

/// Android 上 Google 账号凭证的用户名占位。AccountRepository 靠它区分
/// 「这台设备上已授权」和桌面那种存 client id / refresh token 的凭证。
const googlePlayUser = 'google-play';

/// 桌面授权申请的 scope：只读用户挑的音乐文件夹 + 应用专用隐藏目录里读写
/// （投递箱同步，design.md §19.14 落地注）。refresh token 只带授权当时点头
/// 同意的那几项，所以 AccountRepository 把它存进凭证，升级前连的账号要重新
/// 授权一次才有第二项。
const googleDriveScopes = [
  'https://www.googleapis.com/auth/drive.readonly',
  'https://www.googleapis.com/auth/drive.appdata',
];

/// 取 Google 访问令牌的来源。Android 由 GooglePlayAuth 实现；桌面那条路
/// （refresh token 换访问令牌）留在 AccountRepository._googleProvider 里。
abstract class GoogleTokenSource {
  /// [forceRefresh] 为真表示 Drive 刚拒绝了手里的令牌（401），必须换一个；
  /// [staleToken] 是手里那个（过期的或刚被拒的），实现可以拿它清掉本机缓存。
  Future<GoogleAccessToken> token(
      {required bool forceRefresh, String? staleToken});

  /// 撤销本 App 对这个 Google 账号的授权。尽力而为：账号已不在设备上、
  /// 没有 Google Play 服务都应当静默返回。
  Future<void> revoke(String? account) async {}

  /// 这台设备能不能走这条路（Android：有没有 Google Play 服务）。不能的话
  /// 页面不显示 Google Drive 入口（design.md §19.6 的缺省策略）。
  Future<bool> available() async => true;
}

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
              'scope': googleDriveScopes.join(' '),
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

/// Android：访问令牌由 Google Play 服务的 AuthorizationClient 签发
/// （design.md §19.6）。通道 yinxia/google_auth → GoogleAuthBridge.kt。
/// 代码里不带 client ID：Google Cloud 上登记的是「包名 com.yinxia.app +
/// 签名 SHA-1」，对不上原生侧报 developer。
class GooglePlayAuth implements GoogleTokenSource {
  GooglePlayAuth({MethodChannel? channel})
      : _channel = channel ?? const MethodChannel('yinxia/google_auth');

  final MethodChannel _channel;

  /// Google 的访问令牌约一小时有效；AuthorizationResult 不带有效期，按
  /// 五十分钟算，宁可提前换新的。
  static const tokenLifetime = Duration(minutes: 50);

  @override
  Future<GoogleAccessToken> token(
      {required bool forceRefresh, String? staleToken}) async {
    final Map<dynamic, dynamic>? result;
    try {
      result = await _channel.invokeMethod<Map<dynamic, dynamic>>('authorize', {
        // 过期或被拒掉的旧令牌先让原生侧从 Google Play 服务的缓存里清掉，
        // 否则 authorize() 可能把同一个令牌原样发回来。
        if (staleToken != null) 'clearToken': staleToken,
      });
    } on PlatformException catch (e) {
      throw StorageException(
          switch (e.code) {
            'network' => StorageErrorCode.offline,
            'unavailable' => StorageErrorCode.unsupported,
            _ => StorageErrorCode.authRequired,
          },
          switch (e.code) {
            'cancelled' => '已取消 Google 授权',
            'network' => '无法连接 Google Play 服务，请检查网络后重试',
            'update' => 'Google Play 服务版本太旧，请先更新再连接 Google Drive',
            'unavailable' => '这台设备没有 Google Play 服务，无法连接 Google Drive',
            'developer' => '此安装包的包名或签名没有在 Google Cloud 注册，无法连接 Google Drive',
            _ => 'Google 授权失败${e.message == null ? '' : '（${e.message}）'}',
          });
    } on MissingPluginException {
      throw const StorageException(
          StorageErrorCode.authRequired, 'Google Play 服务接口不可用');
    }
    final accessToken = result?['accessToken'] as String?;
    if (accessToken == null || accessToken.isEmpty) {
      throw const StorageException(
          StorageErrorCode.protocol, 'Google Play 服务没有返回访问令牌');
    }
    return (
      accessToken: accessToken,
      expires: DateTime.now().add(tokenLifetime)
    );
  }

  @override
  Future<void> revoke(String? account) async {
    try {
      await _channel.invokeMethod<void>('revoke', {'account': account});
    } on PlatformException {
      // 撤销是尽力而为：账号已经从设备上删掉时会走到这里，本地记录照删。
    } on MissingPluginException {
      // 同上。
    }
  }

  @override
  Future<bool> available() async {
    try {
      return await _channel.invokeMethod<bool>('available') ?? false;
    } on PlatformException {
      return false;
    } on MissingPluginException {
      return false;
    }
  }
}
