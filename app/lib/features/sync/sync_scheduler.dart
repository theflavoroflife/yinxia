// design.md §6.7 补遗：定时同步。配对且开了自动同步时每 N 分钟在后台跑一轮
// `SyncEngine.syncOnce`；`start()` 先立刻跑一轮（顶替以前的「启动时同步」）。
//
// 两条规矩：
//   · 同一时刻只跑一轮——上一轮还没结束（NAS 慢）就跳过这一次，不排队堆积；
//     设置页点「立即同步」时定时器刚好触发，由 SyncEngine 共用同一轮；
//   · 失败只记一行。定时同步是后台的事，服务器关着很正常（笔记本带出门了），
//     不该弹 SnackBar 打扰人；结果体现在设置页的「上次同步」上。
import 'dart:async';

import 'package:flutter/foundation.dart';

import 'sync_engine.dart';

class SyncScheduler {
  SyncScheduler(this._engine, {this.minutes = 15, this.onSynced});

  final SyncEngine _engine;

  /// 间隔（分钟）。改了要 `restart()`。
  int minutes;

  /// 每轮成功后的回调（用例 / 将来的托盘提示用）；失败不调。
  void Function(SyncReport report)? onSynced;

  Timer? _timer;
  bool _running = false;
  bool _disposed = false;

  bool get isRunning => _timer != null;

  void start() {
    if (_disposed) return;
    _timer?.cancel();
    _timer =
        Timer.periodic(Duration(minutes: minutes), (_) => unawaited(tick()));
    unawaited(tick());
  }

  void stop() {
    _timer?.cancel();
    _timer = null;
  }

  /// 跑一轮；上一轮没结束就跳过。
  @visibleForTesting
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
