// design.md §19.6：百度网盘的设备码授权（开放平台「设备码模式」，不需要回调
// 地址，Windows / Android 同一条路）：
//
//   1. GET https://openapi.baidu.com/oauth/2.0/device/code
//          ?response_type=device_code&client_id=<AppKey>&scope=basic,netdisk
//      → {device_code, user_code, verification_url, qrcode_url, expires_in: 300, interval: 5}
//   2. 用户在浏览器里打开 verification_url、登录网盘、输入 user_code 并确认；
//   3. 客户端按 interval 轮询 GET oauth/2.0/token
//          ?grant_type=device_token&code=<device_code>&client_id&client_secret
//      → 成功 {expires_in: 2592000, refresh_token, access_token, scope}；
//        没好 {error: authorization_pending | slow_down | expired_token |
//              authorization_declined | invalid_client | invalid_request …}
//   4. access_token 约 30 天；过期后用 refresh_token 换（grant_type=refresh_token）。
//      **refresh_token 只能用一次**：每次续期都会发一个新的、旧的立刻作废，
//      拿到新的必须马上落盘（AccountRepository._baiduProvider 负责存）；续期请求
//      失败时旧的也可能已经作废，只能重新授权，不能拿旧的循环重试。
//
// 开放平台的接口都要求 `User-Agent: pan.baidu.com`（少了会被当防盗链）。
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:yinxia/l10n/yx_l10n.dart';

import 'build_secrets.dart';
import 'http_factory.dart';
import 'storage_provider.dart';

/// 一次设备码授权的凭证：[deviceCode] 拿去换令牌，[userCode] 给用户看。
class BaiduDeviceCode {
  const BaiduDeviceCode({
    required this.deviceCode,
    required this.userCode,
    required this.verificationUrl,
    required this.expiresIn,
    required this.interval,
  });

  final String deviceCode;
  final String userCode;
  final String verificationUrl;
  final int expiresIn;
  final int interval;

  /// 用户要去的那一页。接口给的地址不在 openapi.baidu.com 上时用官方文档里
  /// 的那个，不让接口响应把人带到别处。
  Uri get verificationUri {
    final given = Uri.tryParse(verificationUrl);
    return given != null &&
            given.scheme == 'https' &&
            given.host == 'openapi.baidu.com'
        ? given
        : Uri.https('openapi.baidu.com', '/device');
  }
}

typedef BaiduSession = ({
  String accessToken,
  String refreshToken,
  DateTime expires
});

/// 百度网盘账号在凭证库里的用户名（密码字段放令牌 JSON，见
/// AccountRepository._saveBaidu）。
const baiduUser = 'baidu';

class BaiduAuth {
  BaiduAuth(this.app,
      {Uri? oauthEndpoint,
      HttpClient? client,
      Future<void> Function(Duration)? delay})
      : _oauth = oauthEndpoint ?? Uri.https('openapi.baidu.com', '/oauth/2.0'),
        // 不传 client 时直连；代理由 AccountRepository 决定（FR-7.7）。
        _client = client ?? (storageHttpClient()..autoUncompress = true),
        _delay = delay ?? Future<void>.delayed;

  final BaiduApp app;
  final Uri _oauth;
  final HttpClient _client;

  /// 轮询间隔；用例里换成不真等的版本。
  final Future<void> Function(Duration) _delay;
  static const _timeout = Duration(seconds: 20);

  static const _scope = 'basic,netdisk';

  Future<BaiduDeviceCode> requestDeviceCode() async {
    final json = await _get('device/code', {
      'response_type': 'device_code',
      'client_id': app.appKey,
      'scope': _scope,
    });
    final deviceCode = json['device_code'];
    final userCode = json['user_code'];
    final url = json['verification_url'];
    final expiresIn = json['expires_in'];
    final interval = json['interval'];
    if (deviceCode is! String ||
        deviceCode.isEmpty ||
        userCode is! String ||
        userCode.isEmpty ||
        url is! String ||
        url.isEmpty ||
        expiresIn is! int ||
        expiresIn <= 0 ||
        interval is! int ||
        interval < 0) {
      throw StorageException(StorageErrorCode.protocol, yxTr('百度网盘返回的授权码不完整'));
    }
    return BaiduDeviceCode(
        deviceCode: deviceCode,
        userCode: userCode,
        verificationUrl: url,
        expiresIn: expiresIn,
        interval: interval);
  }

  /// 轮询到用户在网页上点完确认为止。[cancelled] 每轮问一次，关掉授权对话框
  /// 就停。抛 StorageException：authRequired（超时 / 被拒绝 / 应用配置不对）、
  /// offline、protocol。
  Future<BaiduSession> waitForApproval(BaiduDeviceCode code,
      {bool Function()? cancelled}) async {
    final deadline = DateTime.now().add(Duration(seconds: code.expiresIn));
    var interval = code.interval;
    while (true) {
      await _delay(Duration(seconds: interval));
      if (cancelled?.call() ?? false) {
        throw StorageException(
            StorageErrorCode.authRequired, yxTr('已取消百度网盘授权'));
      }
      final json = await _get('token', {
        'grant_type': 'device_token',
        'code': code.deviceCode,
        'client_id': app.appKey,
        'client_secret': app.secretKey,
      });
      final session = _session(json, fallbackRefresh: '');
      if (session != null) return session;
      switch (json['error']) {
        case 'authorization_pending':
          if (DateTime.now().isAfter(deadline)) {
            throw StorageException(
                StorageErrorCode.authRequired, yxTr('百度网盘授权已超时，请重试'));
          }
        case 'slow_down':
          interval += 5;
        case 'expired_token':
          throw StorageException(
              StorageErrorCode.authRequired, yxTr('百度网盘授权已超时，请重试'));
        case 'authorization_declined':
          throw StorageException(
              StorageErrorCode.authRequired, yxTr('已拒绝百度网盘授权'));
        case 'invalid_client':
        case 'unauthorized_client':
          throw StorageException(StorageErrorCode.unsupported,
              yxTr('此构建配置的百度网盘应用（AppKey / SecretKey）不对'));
        default:
          throw StorageException(StorageErrorCode.protocol, yxTr('百度网盘授权请求失败'));
      }
    }
  }

  /// 用 refresh_token 换新的 access_token。失败时抛 authRequired——按开放平台
  /// 的说法，旧的 refresh_token 此时已经作废，调用方必须让用户重新授权，不能
  /// 再拿它试一次。
  Future<BaiduSession> refresh(String refreshToken) async {
    final json = await _get('token', {
      'grant_type': 'refresh_token',
      'refresh_token': refreshToken,
      'client_id': app.appKey,
      'client_secret': app.secretKey,
    });
    final session = _session(json, fallbackRefresh: refreshToken);
    if (session == null) {
      final err = json['error'];
      throw StorageException(
        StorageErrorCode.authRequired,
        err is String
            ? yxTr('百度网盘授权已失效，请重新授权（{error}）', {'error': err})
            : yxTr('百度网盘授权已失效，请重新授权'),
      );
    }
    return session;
  }

  static BaiduSession? _session(Map<String, dynamic> json,
      {required String fallbackRefresh}) {
    final access = json['access_token'];
    final refresh = json['refresh_token'] ?? fallbackRefresh;
    final expires = json['expires_in'];
    if (access is! String ||
        access.isEmpty ||
        refresh is! String ||
        refresh.isEmpty) {
      return null;
    }
    return (
      accessToken: access,
      refreshToken: refresh,
      expires: DateTime.now().add(
          Duration(seconds: expires is int && expires > 0 ? expires : 1800))
    );
  }

  Future<Map<String, dynamic>> _get(
      String path, Map<String, String> query) async {
    final uri = _oauth.resolve(path).replace(queryParameters: query);
    try {
      final request = await _client.getUrl(uri).timeout(_timeout);
      request.followRedirects = false;
      request.headers.set(HttpHeaders.userAgentHeader, 'pan.baidu.com');
      final response = await request.close().timeout(_timeout);
      final text =
          await response.transform(utf8.decoder).join().timeout(_timeout);
      final json = jsonDecode(text);
      if (json is! Map) {
        throw StorageException(
            StorageErrorCode.protocol, yxTr('百度网盘授权服务返回了无法读取的响应'));
      }
      // 令牌没到时错误也走 JSON（HTTP 400/200 都见过），交给调用方看 error 字段；
      // 只有既没有令牌也没有 error 的非 200 才按状态码报。
      if (response.statusCode != 200 &&
          json['access_token'] == null &&
          json['error'] == null) {
        throw StorageException(
            response.statusCode < 500
                ? StorageErrorCode.authRequired
                : StorageErrorCode.offline,
            yxTr('百度网盘授权请求失败（HTTP {status}）', {'status': response.statusCode}));
      }
      return json.cast<String, dynamic>();
    } on SocketException {
      throw StorageException(StorageErrorCode.offline, yxTr('无法连接百度网盘授权服务'));
    } on HandshakeException {
      throw StorageException(
          StorageErrorCode.offline, yxTr('无法验证百度网盘授权服务的 HTTPS 连接'));
    } on HttpException {
      throw StorageException(
          StorageErrorCode.protocol, yxTr('百度网盘授权服务的 HTTP 连接中断'));
    } on FormatException {
      throw StorageException(
          StorageErrorCode.protocol, yxTr('百度网盘授权服务返回了无法读取的响应'));
    } on TimeoutException {
      throw StorageException(StorageErrorCode.offline, yxTr('连接百度网盘授权服务超时'));
    }
  }
}
