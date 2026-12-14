// 设置页「网页访问」卡的开关文件（design.md §23.4「开关文件」、§23.8 第 7 步）：
// 设置页只 import 这一个文件。原生那一支（web_access_card_io.dart）是真正的卡；
// 浏览器里编的是替身（设置页本身在网页上不会被走到，替身只为让开关文件在
// 网页上也编得过）。
export 'web_access_card_stub.dart'
    if (dart.library.io) 'web_access_card_io.dart';
