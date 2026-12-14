// design.md §23.2 / §23.3：网页服务自己的几个错误码，以及「回一个信封形状的错误
// 响应」的共用函数。
//
// 核心方法的错误照核心的信封原样回（`{"ok":false,"error":{"code","message"}}`，
// §4.4）；服务自己拒绝请求时（没配对、配对码不对、方法不在白名单里……）也用
// 同一个形状，码用下面这几个，和核心的码（CoreErrorCodes）不重名。
// 这样 curl 排查和浏览器那端（WebCoreClient）看到的东西是一致的。
import 'dart:convert';
import 'dart:io';

/// 网页服务自己产生的错误码（design.md §23.2、§23.3）。
abstract final class WebErrorCodes {
  /// 请求体不是合法的 JSON 对象，或者缺了该有的字段。
  static const badRequest = 'bad_request';

  /// 没有会话、会话被解除了（401）。
  static const unauthorized = 'unauthorized';

  /// 改东西的请求来自别的网页（Origin 对不上，403）。
  static const forbidden = 'forbidden';

  /// 配对码不对、过期或作废（403）。
  static const pairingRejected = 'pairing_rejected';

  /// 这个地址刚才配对错得太多（429）。
  static const tooManyRequests = 'too_many_requests';

  /// 请求体太大（413）。
  static const tooLarge = 'too_large';

  /// 请求的 HTTP 方法不对（405）。
  static const methodNotAllowedHttp = 'http_method_not_allowed';

  /// 文件已经不在了（音频 410）。
  static const gone = 'gone';

  /// 上游（本机媒体代理、NAS / 网盘）读不到（502）。
  static const badGateway = 'bad_gateway';

  /// 服务内部出了错（500）。
  static const internal = 'internal';
}

/// 回一个信封形状的错误响应并关掉响应。
void sendEnvelopeError(
  HttpResponse response,
  int status, {
  required String code,
  required String message,
}) {
  response.statusCode = status;
  response.headers.contentType = ContentType.json;
  response.headers.set(HttpHeaders.cacheControlHeader, 'no-store');
  response.write(jsonEncode(<String, dynamic>{
    'ok': false,
    'error': <String, dynamic>{'code': code, 'message': message},
  }));
}

/// 回一个信封形状的成功响应并关掉响应。
void sendEnvelopeData(HttpResponse response, Map<String, dynamic> data) {
  response.statusCode = HttpStatus.ok;
  response.headers.contentType = ContentType.json;
  response.headers.set(HttpHeaders.cacheControlHeader, 'no-store');
  response.write(jsonEncode(<String, dynamic>{'ok': true, 'data': data}));
}
