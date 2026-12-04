// design.md §19.2 #12 的「本机资料一变就安排一轮同步」。
//
// 收藏、歌单、播放记录这些 FFI 不发事件（AGENTS.md），核心那边没有「资料变了」
// 的信号可听，所以由 Repository 的写方法在改完之后调一下 [bump]：重开一个
// 10 秒的计时器，到点跑一轮 [run]。连着改十次只跑一轮。
//
// [run] 由 `syncSchedulerProvider` 在建调度器时接上（调度器的 `tick`，上一轮
// 没结束会跳过）；没有调度器（没配对、同步关着）时是空的，bump 空转。之所以
// 不让触发器自己去读调度器：Repository 的 provider → 触发器 → 调度器 → 引擎 →
// L2 → Repository 的 provider，会绕成一圈顶层变量的循环推导。
// 回前台（AppLifecycleListener.onResume）走 [kick]：不等，立刻跑。
import 'dart:async';

import 'package:flutter/foundation.dart' show debugPrint;

class SyncTrigger {
  SyncTrigger({this.run, this.debounce = const Duration(seconds: 10)});

  /// 到点要跑的那一轮；null = 现在没有调度器，什么都不做。
  Future<void> Function()? run;

  final Duration debounce;

  Timer? _timer;
  bool _disposed = false;

  bool get pending => _timer != null;

  /// 本机资料变了：[debounce] 之后再没有新的改动就跑一轮。
  void bump() {
    if (_disposed || run == null) return;
    _timer?.cancel();
    _timer = Timer(debounce, () {
      _timer = null;
      unawaited(_fire());
    });
  }

  /// 立刻跑一轮（回前台）。挂着的防抖计时器作废——马上就要跑了。
  void kick() {
    if (_disposed) return;
    _timer?.cancel();
    _timer = null;
    unawaited(_fire());
  }

  Future<void> _fire() async {
    final run = this.run;
    if (run == null) return;
    try {
      await run();
    } on Object catch (e) {
      debugPrint('触发同步失败：$e');
    }
  }

  void dispose() {
    _disposed = true;
    _timer?.cancel();
    _timer = null;
  }
}
