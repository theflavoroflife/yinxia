// 曲源层的 HTTP 抽象：接口窄到只有一个 GET，为的是用例里可以整个换掉
// （和核心侧 download/http_client 的做法一致，test_http_client / 假 transport
// 那套）。
//
// 这个文件不碰 IO，网页上也要编它（design.md §23.4）。原生实现是 dart:io 的
// IoSourceHttpClient（source_http_io.dart），经开关文件 source_http_factory.dart
// 拿到；网页那一支（第 6 步）是浏览器的 fetch。
//
// 请求的合规层（限速/并发/重试）不在这——见 throttled_http.dart，它包在
// 任意 SourceHttpClient 外面。
library;

import 'dart:async';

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
