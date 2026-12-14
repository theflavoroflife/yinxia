// 曲源层 HTTP 出口的网页那一支——还没有（design.md §23.4，第 6 步接浏览器的
// fetch）。先占着名字，让开关文件两边一致、共用的代码在网页上编得过。
import 'source_http.dart';

SourceHttpClient createSourceHttpClient({
  Duration timeout = const Duration(seconds: 15),
}) =>
    throw UnsupportedError('网页上的曲源 HTTP 出口还没有接（design.md §23.8 第 6 步）');

void closeSourceHttpClient(SourceHttpClient client) {}
