// SourceHttpClient 的 dart:io 实现（design.md §23.4：碰 IO 的放在 _io 文件里，
// 共用的代码经开关文件 source_http_factory.dart 拿它，不直接 import 这里）。
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:yinxia/l10n/yx_l10n.dart';

import 'source_http.dart';

/// dart:io 的真实现。`HttpClient` 可注入是为了将来需要挂代理/证书之类的
/// 定制（以及测试里想关 keep-alive）。
class IoSourceHttpClient implements SourceHttpClient {
  IoSourceHttpClient({
    this.timeout = const Duration(seconds: 15),
    HttpClient? io,
  }) : _io = io ?? HttpClient();

  final Duration timeout;
  final HttpClient _io;

  @override
  Future<SourceHttpResponse> get(Uri url,
      {Map<String, String>? headers}) async {
    try {
      final request = await _io.getUrl(url);
      headers?.forEach(request.headers.set);
      final response = await request.close().timeout(timeout);
      final body = await response
          .transform(const Utf8Decoder(allowMalformed: true))
          .join()
          .timeout(timeout);
      return SourceHttpResponse(status: response.statusCode, body: body);
    } on TimeoutException catch (e) {
      throw SourceHttpException(
          yxTr('请求超时: {message}', {'message': e.message ?? ''}));
    } on IOException catch (e) {
      // SocketException / HttpException / HandshakeException（TLS：证书、
      // 握手被中间人掐断）都是 IOException——一律「网络错误」，别让 TLS
      // 失败漏成未翻译的异常。
      throw SourceHttpException(yxTr('网络错误: {error}', {'error': e}));
    }
  }

  /// 关掉底层连接池。provider 重建（换 clientId）时调，不然每换一次漏
  /// 一个 HttpClient 和它的 keep-alive 连接。
  void close() => _io.close(force: true);
}
