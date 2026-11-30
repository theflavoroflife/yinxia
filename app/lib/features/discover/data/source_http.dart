// 曲源层的 HTTP 抽象：接口窄到只有一个 GET，为的是用例里可以整个换掉
// （和核心侧 download/http_client 的做法一致，test_http_client / 假 transport
// 那套）。真实现走 dart:io。
//
// 请求的合规层（限速/并发/重试）不在这——见 throttled_http.dart，它包在
// 任意 SourceHttpClient 外面。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

class SourceHttpResponse {
  const SourceHttpResponse({required this.status, required this.body});

  final int status;

  /// 响应体（按 UTF-8 解，容错替换坏字节：比让整页搜索因为 CDN 塞了
  /// 一个坏字符而失败合算，反正非法 JSON 会另走 badResponse）。
  final String body;
}

/// 网络层错误（连不上、超时、TLS 失败）。曲源层不区分"哪种网络问题"，
/// 一律翻译成 SourceException(network)——那是 UI 该说「曲源暂不可用」的
/// 场景（§6.4）。HTTP 4xx/5xx **不是**异常：它是拿到了的响应。
class SourceHttpException implements Exception {
  const SourceHttpException(this.message);

  final String message;

  @override
  String toString() => 'SourceHttpException: $message';
}

abstract class SourceHttpClient {
  Future<SourceHttpResponse> get(Uri url, {Map<String, String>? headers});
}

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
  Future<SourceHttpResponse> get(Uri url, {Map<String, String>? headers}) async {
    try {
      final request = await _io.getUrl(url);
      headers?.forEach(request.headers.set);
      final response = await request.close().timeout(timeout);
      final body =
          await response.transform(const Utf8Decoder(allowMalformed: true))
              .join()
              .timeout(timeout);
      return SourceHttpResponse(status: response.statusCode, body: body);
    } on TimeoutException catch (e) {
      throw SourceHttpException('请求超时: ${e.message ?? ''}');
    } on IOException catch (e) {
      // SocketException / HttpException / HandshakeException（TLS：证书、
      // 握手被中间人掐断）都是 IOException——一律「网络错误」，别让 TLS
      // 失败漏成未翻译的异常。
      throw SourceHttpException('网络错误: $e');
    }
  }

  /// 关掉底层连接池。provider 重建（换 clientId）时调，不然每换一次漏
  /// 一个 HttpClient 和它的 keep-alive 连接。
  void close() => _io.close(force: true);
}
