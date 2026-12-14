// 曲源层 HTTP 出口的开关（design.md §23.4「三种手法」第 2 条）：原生是 dart:io
// 的连接池（source_http_io.dart）；网页那一支（浏览器的 fetch）到第 6 步再接，
// 现在 stub 里直接抛。要用它的地方（main.dart、discover/providers.dart）只
// import 这个文件——它们自己要在网页上编得过，不能直接 import dart:io 那一份。
export 'source_http_factory_stub.dart'
    if (dart.library.io) 'source_http_factory_io.dart';
