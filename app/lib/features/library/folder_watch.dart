// 监视文件夹（design.md §13.1）的开关：电脑 / 手机上按设置起一个 FolderWatcher
// （dart:io 的目录监视，folder_watcher.dart）；网页上没有——曲库在电脑上，是那边的
// 音匣在监视，浏览器只收 /api/events。library/providers.dart 转出它；壳和设置页只是
// 「读一次让它活着 / 改开关后让它重建」，不关心它是什么。
export 'folder_watch_stub.dart' if (dart.library.io) 'folder_watch_io.dart';
