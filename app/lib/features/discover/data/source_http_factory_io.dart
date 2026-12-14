// 曲源层 HTTP 出口的原生实现：dart:io 的连接池。只有开关文件
// source_http_factory.dart 的 io 那一支指向这里，网页上编不到。
import 'source_http.dart';
import 'source_http_io.dart';

/// App 里曲源共用的出口。[timeout] 是每一阶段的超时（连上、读完）。
SourceHttpClient createSourceHttpClient({
  Duration timeout = const Duration(seconds: 15),
}) =>
    IoSourceHttpClient(timeout: timeout);

/// 关掉底层连接池。provider 重建（换 clientId）时调，不然每换一次漏一个
/// HttpClient 和它的 keep-alive 连接。只认这个开关造出来的客户端，别的实现
/// 什么都不做。
void closeSourceHttpClient(SourceHttpClient client) {
  if (client is IoSourceHttpClient) client.close();
}
