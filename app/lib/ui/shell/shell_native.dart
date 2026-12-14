// 壳里只有原生才有的几样（design.md §23.4、§23.8 第 5 步）：退进程（Ctrl+Q、
// 托盘菜单「退出」的最后一步）和「上次似乎异常退出了」的启动提示（§7.4，要读
// 数据目录里的 crash\、导出日志）。两样都碰文件 / 进程，网页（WASM）上没有
// 对应的东西；壳（app_shell.dart）只从这个开关文件拿，自己不再 import dart:io。
export 'shell_native_stub.dart' if (dart.library.io) 'shell_native_io.dart';
