// 监视文件夹的网页那一支（design.md §23.4）：曲库在电脑上，由那边的音匣监视，
// 浏览器只收 /api/events。占着名字——壳和设置页照常读它、让它重建，什么都不发生。
//
// 类型用 Object? 而不是 void：分析器检查 import 开关文件的代码时永远按这一支算
// （它不认 dart.library.*），用例里按原生那一支的类型 override 它时要能返回一个
// FolderWatcher。
import 'package:flutter_riverpod/flutter_riverpod.dart';

final folderWatcherProvider = Provider<Object?>((ref) => null);
