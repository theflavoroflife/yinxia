// SyncScheduler（design.md §6.7 补遗：定时同步）在假时钟里跑：Timer.periodic
// 只在 fake_async 推进时间时触发，所以 15 分钟就是 elapse 一下的事。
// 引擎用假的（只数 syncOnce 被调了几次）；真正的合并逻辑在 sync_engine_test。
import 'dart:async';

import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:yinxia/features/sync/sync_engine.dart';
import 'package:yinxia/features/sync/sync_scheduler.dart';

const _report = SyncReport(
  pulled: 0,
  pushed: 0,
  applied: 0,
  stale: 0,
  duplicate: 0,
  unresolved: 0,
  failed: 0,
  pending: 0,
);

class _FakeEngine implements SyncRunner {
  int calls = 0;
  Completer<SyncReport>? gate;
  Object? throwNext;

  @override
  Future<SyncReport> syncOnce() {
    calls++;
    if (throwNext != null) {
      final e = throwNext!;
      throwNext = null;
      return Future.error(e);
    }
    if (gate != null) return gate!.future;
    return Future.value(_report);
  }
}

void main() {
  test('start 立刻跑一轮，之后每个间隔一轮；stop 之后就不再跑', () {
    FakeAsync().run((async) {
      final engine = _FakeEngine();
      var synced = 0;
      final scheduler =
          SyncScheduler(engine, minutes: 15, onSynced: (_) => synced++);
      expect(scheduler.isRunning, isFalse);

      scheduler.start();
      expect(scheduler.isRunning, isTrue);
      async.flushMicrotasks();
      expect(engine.calls, 1);
      expect(synced, 1);

      async.elapse(const Duration(minutes: 14));
      expect(engine.calls, 1);
      async.elapse(const Duration(minutes: 1));
      async.flushMicrotasks();
      expect(engine.calls, 2);
      async.elapse(const Duration(minutes: 15));
      async.flushMicrotasks();
      expect(engine.calls, 3);

      scheduler.stop();
      expect(scheduler.isRunning, isFalse);
      async.elapse(const Duration(hours: 3));
      expect(engine.calls, 3);
      scheduler.dispose();
    });
  });

  test('上一轮没跑完就跳过这一次，不堆积', () {
    FakeAsync().run((async) {
      final engine = _FakeEngine()..gate = Completer<SyncReport>();
      final scheduler = SyncScheduler(engine, minutes: 15);
      scheduler.start();
      async.flushMicrotasks();
      expect(engine.calls, 1);

      // 这一轮卡着（NAS 慢）：两个间隔过去都不再起新的。
      async.elapse(const Duration(minutes: 30));
      async.flushMicrotasks();
      expect(engine.calls, 1);

      // 卡着的那轮结束，下一个间隔照常。
      engine.gate!.complete(_report);
      async.flushMicrotasks();
      async.elapse(const Duration(minutes: 15));
      async.flushMicrotasks();
      expect(engine.calls, 2);
      scheduler.dispose();
    });
  });

  test('失败只记一行：不回调、后面的轮次照跑', () {
    FakeAsync().run((async) {
      final engine = _FakeEngine()..throwNext = StateError('nas down');
      var synced = 0;
      final scheduler =
          SyncScheduler(engine, minutes: 5, onSynced: (_) => synced++);
      scheduler.start();
      async.flushMicrotasks();
      expect(engine.calls, 1);
      expect(synced, 0);
      async.elapse(const Duration(minutes: 5));
      async.flushMicrotasks();
      expect(engine.calls, 2);
      expect(synced, 1);
      scheduler.dispose();
    });
  });

  test('dispose 之后 start / tick 都是空操作', () async {
    final engine = _FakeEngine();
    final scheduler = SyncScheduler(engine, minutes: 15);
    scheduler.dispose();
    scheduler.start();
    await scheduler.tick();
    expect(engine.calls, 0);
    expect(scheduler.isRunning, isFalse);
  });

  test('initialDelay：网盘模式启动后先等一会儿再跑第一轮，之后的间隔不变', () {
    FakeAsync().run((async) {
      final engine = _FakeEngine();
      final scheduler = SyncScheduler(engine, minutes: 5);
      scheduler.start(initialDelay: const Duration(seconds: 5));
      async.elapse(const Duration(seconds: 4));
      async.flushMicrotasks();
      expect(engine.calls, 0);
      async.elapse(const Duration(seconds: 1));
      async.flushMicrotasks();
      expect(engine.calls, 1);
      async.elapse(const Duration(minutes: 5));
      async.flushMicrotasks();
      expect(engine.calls, 2);
      // 等的这 5 秒里被 stop 掉：到点也不再跑。
      scheduler.stop();
      scheduler.start(initialDelay: const Duration(seconds: 5));
      scheduler.stop();
      async.elapse(const Duration(seconds: 5));
      async.flushMicrotasks();
      expect(engine.calls, 2);
      scheduler.dispose();
    });
  });

  test('lastSyncAtMs：距上次同步不足一天时启动跳过立即同步，满一天才跑；超过一天则启动后按 initialDelay 立刻同步', () {
    FakeAsync().run((async) {
      final base = DateTime(2026, 12, 17, 12, 0);
      final engine = _FakeEngine();
      final scheduler = SyncScheduler(
        engine,
        minutes: 1440,
        now: () => base,
      );

      // 2 小时前刚同步过：启动后不立刻同步，要等满剩余 22 小时。
      final twoHoursAgo =
          base.subtract(const Duration(hours: 2)).millisecondsSinceEpoch;
      scheduler.start(
        initialDelay: const Duration(seconds: 5),
        lastSyncAtMs: twoHoursAgo,
      );
      expect(scheduler.isRunning, isTrue);
      async.elapse(const Duration(hours: 21, minutes: 59));
      async.flushMicrotasks();
      expect(engine.calls, 0);

      async.elapse(const Duration(minutes: 1));
      async.flushMicrotasks();
      expect(engine.calls, 1);

      // 之后每隔 24 小时跑一轮。
      async.elapse(const Duration(hours: 24));
      async.flushMicrotasks();
      expect(engine.calls, 2);
      scheduler.stop();

      // 超过一天没同步（25 小时前）：下次打开 5 秒后立刻同步一轮。
      final overdue =
          base.subtract(const Duration(hours: 25)).millisecondsSinceEpoch;
      scheduler.start(
        initialDelay: const Duration(seconds: 5),
        lastSyncAtMs: overdue,
      );
      async.elapse(const Duration(seconds: 5));
      async.flushMicrotasks();
      expect(engine.calls, 3);
      scheduler.dispose();
    });
  });
}
