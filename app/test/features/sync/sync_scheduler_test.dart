// SyncScheduler（design.md §6.7 补遗：定时同步）在假时钟里跑：Timer.periodic
// 只在 fake_async 推进时间时触发，所以 15 分钟就是 elapse 一下的事。
// 引擎用假的（只数 syncOnce 被调了几次）；真正的合并逻辑在 sync_engine_test。
import 'dart:async';

import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:yinxia/config/app_config.dart';
import 'package:yinxia/features/sync/data/sync_repository.dart';
import 'package:yinxia/features/sync/data/sync_server.dart';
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

class _FakeEngine extends SyncEngine {
  _FakeEngine() : super(_NoRepo(), _NoServer(), AppConfig.forTesting());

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

class _NoRepo implements SyncRepository {
  @override
  dynamic noSuchMethod(Invocation invocation) => throw UnimplementedError();
}

class _NoServer implements SyncServer {
  @override
  dynamic noSuchMethod(Invocation invocation) => throw UnimplementedError();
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
}
