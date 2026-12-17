// design.md §6.7 补遗：定时同步。配对且开了自动同步时每 N 分钟在后台跑一轮
// `SyncRunner.syncOnce`；`start()` 先立刻跑一轮（顶替以前的「启动时同步」）。
// 网盘投递箱模式（§19.10.10）启动后等 5 秒再跑第一轮，给界面先起来的机会。
//
// 两条规矩：
//   · 同一时刻只跑一轮——上一轮还没结束（NAS 慢）就跳过这一次，不排队堆积；
//     设置页点「立即同步」时定时器刚好触发，由引擎共用同一轮；
//   · 失败只记一行。定时同步是后台的事，服务器关着很正常（笔记本带出门了），
//     不该弹 SnackBar 打扰人；结果体现在设置页的「上次同步」上。
import 'dart:async';

import 'package:flutter/foundation.dart';

import 'sync_engine.dart';

class SyncScheduler {
  SyncScheduler(
    this._engine, {
    this.minutes = 15,
    this.onSynced,
    DateTime Function()? now,
  }) : _now = now ?? DateTime.now;

  final SyncRunner _engine;
  final DateTime Function() _now;

  /// 间隔（分钟）。改了要 `restart()`。
  int minutes;

  /// 每轮成功后的回调（用例 / 将来的托盘提示用）；失败不调。
  void Function(SyncReport report)? onSynced;

  Timer? _timer;

  /// 第一轮之前那一下（[start] 的 initialDelay 或距下次到期剩余时间）。停了就要一起取消，
  /// 不然它会一直挂到到期（到期后看 isRunning 再决定跑不跑，功能上没事，白占着一个
  /// 定时器；widget 用例收尾时会报「还有定时器没清」）。
  Timer? _initial;
  bool _running = false;
  bool _disposed = false;

  bool get isRunning => _timer != null || _initial != null;

  /// [initialDelay] 是到期需要立刻跑第一轮之前等多久；之后的每轮间隔不变。
  /// 传入 [lastSyncAtMs] 时，若距离上次同步尚不足一个周期（例如「每天一次」且几小时前
  /// 刚同步过），则跳过启动后的立即同步，等满一个周期后再触发，避免每次打开都拉云端。
  void start({
    Duration initialDelay = Duration.zero,
    int? lastSyncAtMs,
  }) {
    if (_disposed) return;
    _timer?.cancel();
    _initial?.cancel();
    _timer = null;
    _initial = null;

    final interval = Duration(minutes: minutes);
    if (lastSyncAtMs != null && lastSyncAtMs > 0) {
      final elapsedMs = _now().millisecondsSinceEpoch - lastSyncAtMs;
      if (elapsedMs >= 0 && elapsedMs < interval.inMilliseconds) {
        final remainingMs = interval.inMilliseconds - elapsedMs;
        final wait = remainingMs > initialDelay.inMilliseconds
            ? Duration(milliseconds: remainingMs)
            : initialDelay;
        _initial = Timer(wait, () {
          _initial = null;
          if (_disposed) return;
          _timer = Timer.periodic(interval, (_) => unawaited(tick()));
          unawaited(tick());
        });
        return;
      }
    }

    _timer = Timer.periodic(interval, (_) => unawaited(tick()));
    if (initialDelay == Duration.zero) {
      unawaited(tick());
    } else {
      _initial = Timer(initialDelay, () {
        _initial = null;
        if (!_disposed && isRunning) unawaited(tick());
      });
    }
  }

  void stop() {
    _timer?.cancel();
    _initial?.cancel();
    _initial = null;
    _timer = null;
  }

  /// 跑一轮；上一轮没结束就跳过。定时器、启动、回前台、本机资料改动这几条
  /// 触发（§19.2 #12）最后都落到这里。
  Future<void> tick() async {
    if (_running || _disposed) return;
    _running = true;
    try {
      final report = await _engine.syncOnce();
      if (!_disposed) onSynced?.call(report);
    } on SyncCancelled {
      // 用户解除配对或连接已变更，旧调度器的结果自然失效。
    } on Object catch (e) {
      debugPrint('定时同步失败：$e');
    } finally {
      _running = false;
    }
  }

  void dispose() {
    _disposed = true;
    stop();
  }
}
