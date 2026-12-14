// 壳里各分区的页面按平台各一份（design.md §23.4、§23.8 第 5 步）。发现、
// 文件夹、下载三页只有原生上有：它们的实现一路 import 到 dart:io / 在线曲源 /
// 下载器，网页（WASM）编不过，本来也不在网页的范围里；设置页两边各一份
// （网页上是一个只有外观、解除配对、关于的小页）。壳（app_shell.dart）只从
// 这个开关文件拿这几个页面和「哪些分区没有」（[kHiddenSections]）；侧栏、
// 窄屏的底部 Tab、「我的」的入口都据它不出。
export 'pages_stub.dart' if (dart.library.io) 'pages_io.dart';
