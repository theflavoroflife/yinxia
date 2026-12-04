// 测试用的假百度开放平台授权服务（design.md §19.6 设备码模式）：
//   · 不带 grant_type 的请求 = device/code，回设备码（轮询间隔 0，用例不等
//     真时间）；
//   · grant_type=device_token：[approved] 为 true 才发令牌，否则回
//     authorization_pending；
//   · grant_type=refresh_token：每次发一对新令牌（编号递增），[refreshError]
//     非空时回那个 error。
// 发出去的令牌是 access-<编号> / refresh-<编号>；网盘那边（FakePanServer）
// 的 validTokens 要认它们。
import 'dart:convert';
import 'dart:io';

class FakeBaiduOAuth {
  FakeBaiduOAuth._(this.server);
  final HttpServer server;
  bool approved = false;
  String? refreshError;
  int issued = 0;
  final queries = <Map<String, String>>[];

  static Future<FakeBaiduOAuth> start() async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final oauth = FakeBaiduOAuth._(server);
    server.listen((request) async {
      final query = request.uri.queryParameters;
      oauth.queries.add(query);
      final response = request.response;
      response.headers.contentType = ContentType.json;
      switch (query['grant_type']) {
        case 'device_token':
          if (!oauth.approved) {
            response.write(jsonEncode({'error': 'authorization_pending'}));
          } else {
            oauth.issued++;
            response.write(jsonEncode(oauth._token()));
          }
        case 'refresh_token':
          if (oauth.refreshError != null) {
            response.write(jsonEncode({'error': oauth.refreshError}));
          } else {
            oauth.issued++;
            response.write(jsonEncode(oauth._token()));
          }
        default:
          response.write(jsonEncode({
            'device_code': 'dev-1',
            'user_code': 'ABCD1234',
            'verification_url': 'https://openapi.baidu.com/device',
            'qrcode_url':
                'https://openapi.baidu.com/device/qrcode?code=ABCD1234',
            'expires_in': 300,
            'interval': 0,
          }));
      }
      await response.close();
    });
    return oauth;
  }

  Map<String, dynamic> _token() => {
        'expires_in': 2592000,
        'refresh_token': 'refresh-$issued',
        'access_token': 'access-$issued',
        'scope': 'basic netdisk',
      };

  Uri get endpoint => Uri.parse('http://127.0.0.1:${server.port}/oauth/2.0');

  Future<void> close() => server.close(force: true);
}
