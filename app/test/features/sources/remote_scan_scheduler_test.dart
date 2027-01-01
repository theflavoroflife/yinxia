import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:yinxia/config/app_config.dart';
import 'package:yinxia/config/app_config_store.dart';
import 'package:yinxia/core/models/library.dart';
import 'package:yinxia/features/sources/remote_scan_scheduler.dart';
import 'package:yinxia/features/sources/remote_scan_scheduler_provider_io.dart';

void main() {
  group('RemoteScanScheduler', () {
    test('未扫过或超过周期时在 initialDelay 后执行首轮，并按间隔定时重复', () async {
      var runs = 0;
      final reports = <RemoteScanSummary>[];
      final scheduler = RemoteScanScheduler(
        minutes: 60,
        runScan: () async {
          runs++;
          return const RemoteScanSummary(scannedRoots: 1, added: 2);
        },
        onScanned: reports.add,
      );
      addTearDown(scheduler.dispose);

      scheduler.start(initialDelay: const Duration(milliseconds: 20));
      expect(scheduler.isRunning, isTrue);
      expect(runs, 0);

      await Future<void>.delayed(const Duration(milliseconds: 60));
      expect(runs, 1);
      expect(reports, hasLength(1));
      expect(reports.single.added, 2);
      expect(scheduler.busy.value, isFalse);
    });

    test('距上次扫描未满一个周期时跳过启动首轮扫描', () async {
      var runs = 0;
      final now = DateTime(2026, 12, 18, 12, 0);
      final scheduler = RemoteScanScheduler(
        minutes: 360,
        now: () => now,
        runScan: () async {
          runs++;
          return const RemoteScanSummary(scannedRoots: 1);
        },
      );
      addTearDown(scheduler.dispose);

      // 2 小时前刚扫过，周期 6 小时 -> 启动后不立即扫。
      scheduler.start(
        initialDelay: const Duration(milliseconds: 10),
        lastScanAtMs:
            now.subtract(const Duration(hours: 2)).millisecondsSinceEpoch,
      );
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(runs, 0);
      expect(scheduler.isRunning, isTrue);
    });

    test('通过 readLastScanAtMs 异步查到刚扫过时同样跳过首轮', () async {
      var runs = 0;
      final now = DateTime(2026, 12, 18, 12, 0);
      final scheduler = RemoteScanScheduler(
        minutes: 60,
        now: () => now,
        readLastScanAtMs: () async =>
            now.subtract(const Duration(minutes: 15)).millisecondsSinceEpoch,
        runScan: () async {
          runs++;
          return const RemoteScanSummary(scannedRoots: 1);
        },
      );
      addTearDown(scheduler.dispose);

      scheduler.start(initialDelay: const Duration(milliseconds: 10));
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(runs, 0);
      expect(scheduler.isRunning, isTrue);
    });

    test('自动扫描与手动 runExclusive 互斥，防重入', () async {
      final gate = Completer<void>();
      var autoRuns = 0;
      final scheduler = RemoteScanScheduler(
        runScan: () async {
          autoRuns++;
          await gate.future;
          return const RemoteScanSummary(scannedRoots: 1);
        },
      );
      addTearDown(scheduler.dispose);

      // 1) 自动扫描运行期间，手动 runExclusive 直接返回 null，不重入。
      final first = scheduler.tick();
      expect(scheduler.busy.value, isTrue);
      final second = await scheduler.tick();
      expect(second.skipped, isTrue);
      final manual = await scheduler.runExclusive(() async => 'ok');
      expect(manual, isNull);
      gate.complete();
      await first;
      expect(autoRuns, 1);
      expect(scheduler.busy.value, isFalse);

      // 2) 手动 runExclusive 运行期间，自动 tick 跳过。
      final manualGate = Completer<void>();
      final manualFuture = scheduler.runExclusive(() async {
        await manualGate.future;
        return 42;
      });
      expect(scheduler.busy.value, isTrue);
      final skippedDuringManual = await scheduler.tick();
      expect(skippedDuringManual.skipped, isTrue);
      manualGate.complete();
      expect(await manualFuture, 42);
      expect(scheduler.busy.value, isFalse);
    });

    test('扫描异常时静默吞掉并恢复空闲状态，不阻塞后续轮次', () async {
      var attempt = 0;
      final scheduler = RemoteScanScheduler(
        runScan: () async {
          attempt++;
          if (attempt == 1) throw StateError('network offline');
          return const RemoteScanSummary(scannedRoots: 1, added: 1);
        },
      );
      addTearDown(scheduler.dispose);

      final failed = await scheduler.tick();
      expect(failed.failedRoots, 1);
      expect(scheduler.busy.value, isFalse);

      final ok = await scheduler.tick();
      expect(ok.added, 1);
      expect(scheduler.busy.value, isFalse);
    });
  });

  group('AppConfig 远程自动扫描字段', () {
    test('默认值、边界夹断与落盘重载', () async {
      final dir = await Directory.systemTemp.createTemp('yx-remote-cfg-');
      addTearDown(() => dir.delete(recursive: true));

      final config = await loadAppConfig(dir.path);
      expect(config.remoteAutoScan, isTrue);
      expect(config.remoteAutoScanMinutes, 360);
      expect(config.remoteLastAutoScanAt, 0);

      config.remoteAutoScan = false;
      config.remoteAutoScanMinutes = 5; // 下限 15
      config.remoteLastAutoScanAt = 1700000000000;
      await config.save();

      final reloaded = await loadAppConfig(dir.path);
      expect(reloaded.remoteAutoScan, isFalse);
      expect(reloaded.remoteAutoScanMinutes, 15);
      expect(reloaded.remoteLastAutoScanAt, 1700000000000);

      reloaded.remoteAutoScanMinutes = 9999; // 上限 1440
      expect(reloaded.remoteAutoScanMinutes, 1440);
      expect(AppConfig.forTesting().remoteAutoScan, isTrue);
    });
  });

  group('isAutoScannableRemoteRoot', () {
    LibraryRoot makeRoot(String kind,
            {bool enabled = true, String state = 'ready'}) =>
        LibraryRoot.fromJson({
          'id': 'r-$kind',
          'kind': kind,
          'path': '$kind://test/music',
          'enabled': enabled,
          'state': state,
          'accountId': 'acc-1',
        });

    test('跳过只读群晖 NAS，保留 Google Drive 与 WebDAV', () {
      expect(isAutoScannableRemoteRoot(makeRoot('synology')), isFalse);
      expect(isAutoScannableRemoteRoot(makeRoot('gdrive')), isTrue);
      expect(isAutoScannableRemoteRoot(makeRoot('webdav')), isTrue);
      expect(isAutoScannableRemoteRoot(makeRoot('baidu')), isTrue);
      expect(isAutoScannableRemoteRoot(makeRoot('local')), isFalse);
      expect(isAutoScannableRemoteRoot(makeRoot('gdrive', enabled: false)),
          isFalse);
      expect(isAutoScannableRemoteRoot(makeRoot('gdrive', state: 'offline')),
          isFalse);
    });
  });
}
