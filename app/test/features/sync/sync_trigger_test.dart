// SyncTrigger（design.md §19.2 #12 的 10 秒防抖）在假时钟里跑。
import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:yinxia/features/sync/sync_trigger.dart';

void main() {
  test('bump 之后 10 秒内没有新改动才跑；连着 bump 只跑一次', () {
    FakeAsync().run((async) {
      var runs = 0;
      final trigger = SyncTrigger(run: () async => runs++);
      trigger.bump();
      expect(trigger.pending, isTrue);
      async.elapse(const Duration(seconds: 9));
      expect(runs, 0);
      trigger.bump();
      async.elapse(const Duration(seconds: 9, milliseconds: 999));
      expect(runs, 0, reason: '计时器重开');
      async.elapse(const Duration(milliseconds: 1));
      async.flushMicrotasks();
      expect(runs, 1);
      expect(trigger.pending, isFalse);
      trigger.dispose();
    });
  });

  test('kick 立刻跑，挂着的防抖作废；没有 run 时空转', () async {
    FakeAsync().run((async) {
      var runs = 0;
      final trigger = SyncTrigger(run: () async => runs++);
      trigger.bump();
      trigger.kick();
      async.flushMicrotasks();
      expect(runs, 1);
      async.elapse(const Duration(seconds: 30));
      expect(runs, 1, reason: '防抖计时器已经作废');

      final idle = SyncTrigger()..bump();
      expect(idle.pending, isFalse);
      idle.kick();
      async.flushMicrotasks();
      trigger.dispose();
      idle.dispose();
    });
  });

  test('run 抛异常只吞掉；dispose 之后 bump / kick 都是空操作', () async {
    FakeAsync().run((async) {
      var runs = 0;
      final trigger = SyncTrigger(run: () async {
        runs++;
        throw StateError('boom');
      });
      trigger.kick();
      async.flushMicrotasks();
      expect(runs, 1);
      trigger.dispose();
      trigger.bump();
      trigger.kick();
      async.elapse(const Duration(seconds: 30));
      async.flushMicrotasks();
      expect(runs, 1);
    });
  });
}
