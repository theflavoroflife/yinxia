// 配置的读和存的开关（design.md §23.4「三种手法」第 2 条）：原生从数据目录里的
// config.json 读（app_config_file.dart），网页放在浏览器的 localStorage 里
// （app_config_web.dart）。入口（main.dart，网页入口也一样）只 import 这个文件——
// 入口自己要在网页上编得过，不能直接 import 只有一边才编得了的那一份。
//
// 条件 import 的分析器只看写在最前面的那一条地址（design.md §23.4 末尾），所以两边
// 对外的东西要一致：现在都只有 loadAppConfig(String dataDir)。
export 'app_config_web.dart' if (dart.library.io) 'app_config_file.dart';
