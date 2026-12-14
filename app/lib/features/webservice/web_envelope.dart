// design.md §23.2 / §23.3：「回一个信封形状的错误响应」的共用函数，加上网页
// 服务自己的错误码（在 web_error_codes.dart 里，这里转出去——浏览器那一端也要
// 读那几个码，它 import 不了这个文件）。
//
// 核心方法的错误照核心的信封原样回（`{"ok":false,"error":{"code","message"}}`，
// §4.4）；服务自己拒绝请求时（没配对、配对码不对、方法不在白名单里……）也用
// 同一个形状，码用那几个，和核心的码（CoreErrorCodes）不重名。
// 这样 curl 排查和浏览器那端（WebCoreClient）看到的东西是一致的。
import 'dart:convert';
import 'dart:io';

export 'web_error_codes.dart';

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
