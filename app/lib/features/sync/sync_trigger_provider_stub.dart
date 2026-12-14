// 同步触发器的网页那一支（design.md §23.4）：浏览器里改了的资料经网页服务写进
// 电脑上的核心，要同步也是那边的事（第 6 步：服务在写操作之后戳电脑上的触发器）。
// 这里给一个没人接 run 的触发器，Repository 的 onLocalChange 照常调 bump，空转。
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'sync_trigger.dart';

final syncTriggerProvider = Provider<SyncTrigger>((ref) {
  final trigger = SyncTrigger();
  ref.onDispose(trigger.dispose);
  return trigger;
});
