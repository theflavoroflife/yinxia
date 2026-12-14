// 定时同步的网页那一支（design.md §23.4）：浏览器里没有调度器。占着名字——壳
// 照常读它一次，什么都不发生。类型见 folder_watch_stub.dart 的说明。
import 'package:flutter_riverpod/flutter_riverpod.dart';

final syncSchedulerProvider = Provider<Object?>((ref) => null);
