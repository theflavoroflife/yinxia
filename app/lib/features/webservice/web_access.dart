// 网页访问接到 App 上的开关文件（design.md §23.4「开关文件」、§23.8 第 7 步）：
// 壳的启动 / 退出和设置页只 import 这一个文件。原生那一支（web_access_io.dart）
// 里是 dart:io 的 WebAccessController 和把 App 侧的回调接好的 provider；浏览器
// 里编的是替身。写在最前面的是替身，所以 flutter analyze 按替身检查调用处
// ——两支的名字和签名要对得上。
export 'web_access_stub.dart' if (dart.library.io) 'web_access_io.dart';
