// 配置的读和存的开关（design.md §23.4「三种手法」第 2 条）：原生从数据目录里的
// config.json 读（app_config_file.dart）；网页那一支（浏览器存储，第 6 步）还没有，
// stub 里直接抛。入口（main.dart，网页入口也一样）只 import 这个文件——入口
// 自己要在网页上编得过，不能直接 import 读文件的那一份。
export 'app_config_store_stub.dart' if (dart.library.io) 'app_config_file.dart';
