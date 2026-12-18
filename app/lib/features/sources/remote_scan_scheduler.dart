// 远程音乐源定时自动扫描（Google Drive / WebDAV / 百度网盘增量同步新增歌曲）。
//
// 纯 Dart 调度器，不碰 dart:io，方便单元测试。行为向 SyncScheduler 看齐：
//   · 同一时刻只跑一轮（自动定时与手动触发共用互斥锁，不并发撞车）；
//   · 启动后延迟 initialDelay（默认 10 秒）检查距上次扫描是否已满一个周期：
//     未满则跳过本次并把下一次对齐到剩余时间，避免频繁重启反复拉目录；
//     已满则立刻跑一轮增量扫描，之后按固定间隔持续在后台运行（PC 挂托盘也生效）；
//   · 后台失败只记一行日志，不弹 SnackBar 打扰用户。
import 'dart:async';

import 'package:flutter/foundation.dart';

/// 一轮远程自动扫描的结果摘要。
class RemoteScanSummary {
  const RemoteScanSummary({
    this.scannedRoots = 0,
    this.added = 0,
    this.updated = 0,
    this.removed = 0,
    this.failedRoots = 0,
    this.skipped = false,
  });

  final int scannedRoots;
  final int added;
  final int updated;
  final int removed;
  final int failedRoots;

  /// 因正在扫描或没有就绪的远程目录而跳过。
  final bool skipped;

  bool get hasChanges => added > 0 || updated > 0 || removed > 0;
}

class RemoteScanScheduler {
  RemoteScanScheduler({
    required Future<RemoteScanSummary> Function() runScan,
    Future<int> Function()? readLastScanAtMs,
    this.minutes = 360,
    this.onScanned,
    DateTime Function()? now,
  })  : _runScan = runScan,
        _readLastScanAtMs = readLastScanAtMs,
        _now = now ?? DateTime.now;

  final Future<RemoteScanSummary> Function() _runScan;
  final Future<int> Function()? _readLastScanAtMs;
  final DateTime Function() _now;

  /// 扫描间隔（分钟）。改了后需重新 start 或重建调度器。
  int minutes;

  /// 每轮扫描完成后的回调（无论有无新增；skipped 或异常不调）。
  void Function(RemoteScanSummary summary)? onScanned;

  /// 当前是否正在进行远程扫描（包括手动通过 [runExclusive] 占用的情况）。
  final ValueNotifier<bool> busy = ValueNotifier<bool>(false);

  Timer? _timer;
  Timer? _initial;
  bool _running = false;
  bool _disposed = false;

  bool get isRunning => _timer != null || _initial != null;
  bool get isScanning => _running;

  /// 启动定时调度。
  ///
  /// [initialDelay] 给 App 留出冷启动稳定时间；到期后若 [lastScanAtMs]（或
  /// [_readLastScanAtMs] 返回值）距今不足一个周期，则延迟到满周期后再执行首轮。
  void start({
    Duration initialDelay = const Duration(seconds: 10),
    int? lastScanAtMs,
  }) {
    if (_disposed) return;
    stop();

    final interval = Duration(minutes: minutes);
    if (lastScanAtMs != null && lastScanAtMs > 0) {
      final remaining = _remainingBeforeNext(lastScanAtMs, interval);
      if (remaining != null) {
        final wait = remaining > initialDelay ? remaining : initialDelay;
        _initial = Timer(wait, () {
          _initial = null;
          if (_disposed) return;
          _timer = Timer.periodic(interval, (_) => unawaited(tick()));
          unawaited(tick());
        });
        return;
      }
    }

    if (initialDelay == Duration.zero) {
      unawaited(_runStartupCheck(interval));
    } else {
      _initial = Timer(initialDelay, () {
        _initial = null;
        if (_disposed) return;
        unawaited(_runStartupCheck(interval));
      });
    }
  }

  Future<void> _runStartupCheck(Duration interval) async {
    if (_disposed) return;
    final reader = _readLastScanAtMs;
    if (reader != null) {
      try {
        final lastMs = await reader();
        if (_disposed) return;
        if (lastMs > 0) {
          final remaining = _remainingBeforeNext(lastMs, interval);
          if (remaining != null) {
            _initial = Timer(remaining, () {
              _initial = null;
              if (_disposed) return;
              _timer = Timer.periodic(interval, (_) => unawaited(tick()));
              unawaited(tick());
            });
            return;
          }
        }
      } on Object catch (e) {
        debugPrint('远程自动扫描：读取上次扫描时间失败：$e');
      }
    }
    if (_disposed) return;
    _timer = Timer.periodic(interval, (_) => unawaited(tick()));
    await tick();
  }

  Duration? _remainingBeforeNext(int lastScanAtMs, Duration interval) {
    final elapsedMs = _now().millisecondsSinceEpoch - lastScanAtMs;
    if (elapsedMs >= 0 && elapsedMs < interval.inMilliseconds) {
      return Duration(milliseconds: interval.inMilliseconds - elapsedMs);
    }
    return null;
  }

  void stop() {
    _timer?.cancel();
    _initial?.cancel();
    _timer = null;
    _initial = null;
  }

  /// 在与自动扫描互斥的前提下执行一段手动扫描操作。若当前已有扫描在进行，
  /// 直接返回 null（由调用方决定提示或等待）。
  Future<T?> runExclusive<T>(Future<T> Function() action) async {
    if (_running || _disposed) return null;
    _running = true;
    busy.value = true;
    try {
      return await action();
    } finally {
      _running = false;
      if (!_disposed) busy.value = false;
    }
  }

  /// 立即执行一轮自动扫描；上一轮（或手动扫描）尚未结束时跳过。
  Future<RemoteScanSummary> tick() async {
    if (_running || _disposed) return const RemoteScanSummary(skipped: true);
    _running = true;
    busy.value = true;
    try {
      final summary = await _runScan();
      if (!_disposed && !summary.skipped) {
        onScanned?.call(summary);
      }
      return summary;
    } on Object catch (e) {
      debugPrint('定时远程扫描失败：$e');
      return const RemoteScanSummary(failedRoots: 1);
    } finally {
      _running = false;
      if (!_disposed) busy.value = false;
    }
  }

  void dispose() {
    _disposed = true;
    stop();
    busy.dispose();
  }
}
