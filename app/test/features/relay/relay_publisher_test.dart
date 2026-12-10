// RelayPublisher（design.md §21.3）对着真的 PlayerService + 假后端，在假时钟里跑：
// 什么时候写本机那一行、写的是什么、什么时候安排一轮同步。播放器的状态机本身
// 在 playback/player_service_test 里已经全测，这里只看「播放器的通知 → 上报」。
//
// 整个用例跑在 FakeAsync 里（Timer.periodic 只在 elapse 时触发），所以正文里不
// await，用 flushMicrotasks；播放器和上报器要在 FakeAsync.run **里面**建——它们
// 内部的 Future / 回调绑在假时钟的 zone 上，出去以后就没有人泵微任务了。
import 'dart:async';

import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:yinxia/features/relay/relay_publisher.dart';
import 'package:yinxia/playback/player_service.dart';

import '../../playback/fake_audio_backend.dart';

/// 记下上报器写了什么、安排了几轮同步。
class _Recorder {
  final samples = <RelaySample>[];
  int syncs = 0;
  int now = 1000;

  /// 「播放记录不上传」开着（本机的播放状态不发）时 sharing 返回 false。
  bool sharing = true;

  /// write 返回 false（核心说曲目不在库里）／抛异常时用。
  bool writeOk = true;
  Object? throwOnWrite;

  Future<bool> write(RelaySample sample) async {
    samples.add(sample);
    final e = throwOnWrite;
    if (e != null) {
      throwOnWrite = null;
      throw e;
    }
    return writeOk;
  }
}

void main() {
  late FakeAudioBackend backend;
  late PlayerService player;

  setUp(() => backend = FakeAudioBackend());

  tearDown(() async {
    player.dispose();
    await backend.close();
  });

  PlayerService newPlayer() => PlayerService(
        backend: backend,
        recordPlay: (_) async {},
        savePosition: (_, __) async {},
        persistSession: (_) async {},
        resolvePath: (id) async => '/music/$id.mp3',
      );

  RelayPublisher newPublisher(_Recorder rec) => RelayPublisher(
        player: player,
        write: rec.write,
        syncSoon: () => rec.syncs++,
        sharing: () => rec.sharing,
        now: () => rec.now,
      )..attach();

  /// 用例退出 FakeAsync 之前把播放器和上报器关掉（见文件头）。
  void finish(FakeAsync async, RelayPublisher publisher) {
    unawaited(player.shutdown());
    async.flushMicrotasks();
    publisher.dispose();
  }

  test('换曲 / 开始播：立刻写一行并安排一轮同步；播放中每 5 秒写一次进度', () {
    final rec = _Recorder();
    FakeAsync().run((async) {
      player = newPlayer();
      final publisher = newPublisher(rec);

      unawaited(player.playQueue(['a', 'b']));
      async.flushMicrotasks();
      expect(player.status, PlayerStatus.playing);
      // loading 那一下不写：换一次曲只有落定后的这一行。
      expect(rec.samples, hasLength(1));
      final first = rec.samples.single;
      expect(first.trackId, 'a');
      expect(first.positionMs, 0);
      expect(first.playing, isTrue);
      expect(first.ratePermille, 1000);
      expect(first.durationMs, 200000);
      expect(first.queueIds, ['a', 'b'], reason: '队列从当前这首起');
      expect(rec.syncs, 1);
      expect(publisher.lastWrittenAt, rec.now);

      // 进度事件本身不写；5 秒的节奏到了才写。
      backend.tick(3000);
      async.flushMicrotasks();
      expect(rec.samples, hasLength(1));
      async.elapse(const Duration(seconds: 4));
      async.flushMicrotasks();
      expect(rec.samples, hasLength(1));
      async.elapse(const Duration(seconds: 1));
      async.flushMicrotasks();
      expect(rec.samples, hasLength(2));
      expect(rec.samples.last.positionMs, 3000);
      expect(rec.samples.last.playing, isTrue);
      expect(rec.syncs, 1, reason: '进度不安排同步');

      finish(async, publisher);
    });
  });

  test('暂停：立刻写「没在播」，之后不再定时写；暂停时拖进度条超过 5 秒才写', () {
    final rec = _Recorder();
    FakeAsync().run((async) {
      player = newPlayer();
      final publisher = newPublisher(rec);
      unawaited(player.playQueue(['a', 'b']));
      async.flushMicrotasks();
      backend.tick(3000);
      async.flushMicrotasks();

      backend.setPlaying(false);
      async.flushMicrotasks();
      expect(player.status, PlayerStatus.paused);
      expect(rec.samples.last.playing, isFalse);
      expect(rec.samples.last.positionMs, 3000);
      expect(rec.syncs, 2);
      final paused = rec.samples.length;
      async.elapse(const Duration(minutes: 2));
      async.flushMicrotasks();
      expect(rec.samples, hasLength(paused), reason: '暂停时没有计时器');

      unawaited(player.seek(6000));
      async.flushMicrotasks();
      expect(rec.samples, hasLength(paused), reason: '只拖了 3 秒：不值得写');

      unawaited(player.seek(15000));
      async.flushMicrotasks();
      expect(rec.samples, hasLength(paused + 1));
      expect(rec.samples.last.positionMs, 15000);
      expect(rec.samples.last.playing, isFalse);
      expect(rec.syncs, 2, reason: '拖进度条不安排同步');

      // 继续播：又是一次翻转。
      backend.setPlaying(true);
      async.flushMicrotasks();
      expect(rec.samples.last.playing, isTrue);
      expect(rec.syncs, 3);

      finish(async, publisher);
    });
  });

  test('下一首：队列从新的当前曲起绕一圈；试听在线曲：只把那一行标成没在播', () {
    final rec = _Recorder();
    FakeAsync().run((async) {
      player = newPlayer();
      final publisher = newPublisher(rec);
      unawaited(player.playQueue(['a', 'b']));
      async.flushMicrotasks();

      unawaited(player.next());
      async.flushMicrotasks();
      expect(player.currentId, 'b');
      expect(rec.samples.last.trackId, 'b');
      expect(rec.samples.last.queueIds, ['b', 'a']);
      expect(rec.syncs, 2);

      unawaited(player.playStream('https://example.com/preview.mp3'));
      async.flushMicrotasks();
      expect(player.status, PlayerStatus.playing);
      expect(player.currentId, isNull);
      final preview = rec.samples.last;
      expect(preview.trackId, isNull);
      expect(preview.playing, isFalse, reason: '试听不是库里的曲：别的设备看到的是「上次播放到」');
      expect(preview.queueIds, isEmpty);
      expect(rec.syncs, 3);

      finish(async, publisher);
    });
  });

  test('启动时恢复上次会话：写「上次播放到」，但不安排同步；点了播放才安排', () {
    final rec = _Recorder();
    FakeAsync().run((async) {
      player = newPlayer();
      final publisher = newPublisher(rec);

      unawaited(player.restoreSession('a', 65000, queueIds: ['a', 'b']));
      async.flushMicrotasks();
      expect(player.status, PlayerStatus.paused);
      expect(rec.samples, hasLength(1));
      expect(rec.samples.single.trackId, 'a');
      expect(rec.samples.single.positionMs, 65000);
      expect(rec.samples.single.playing, isFalse);
      expect(rec.samples.single.queueIds, ['a', 'b']);
      expect(rec.syncs, 0, reason: '调度器启动后本来就有一轮');

      unawaited(player.toggle());
      async.flushMicrotasks();
      expect(rec.samples.last.playing, isTrue);
      expect(rec.syncs, 1);

      finish(async, publisher);
    });
  });

  test('退出收尾：还在播的写最后一次「没在播」；暂停着的不再写；之后什么都不写', () {
    final rec = _Recorder();
    FakeAsync().run((async) {
      player = newPlayer();
      var publisher = newPublisher(rec);
      unawaited(player.playQueue(['a']));
      async.flushMicrotasks();
      backend.tick(7000);
      async.flushMicrotasks();
      final before = rec.samples.length;

      unawaited(publisher.prepareQuit());
      async.flushMicrotasks();
      expect(rec.samples, hasLength(before + 1));
      expect(rec.samples.last.playing, isFalse);
      expect(rec.samples.last.positionMs, 7000);

      backend.setPlaying(false);
      async.flushMicrotasks();
      async.elapse(const Duration(minutes: 1));
      async.flushMicrotasks();
      expect(rec.samples, hasLength(before + 1), reason: '收尾之后不再写');

      // 暂停着的退出：那一行本来就是「没在播」，不再写（也就不会为它多推一轮同步）。
      publisher.dispose();
      publisher = newPublisher(rec);
      final paused = rec.samples.length;
      unawaited(publisher.prepareQuit());
      async.flushMicrotasks();
      expect(rec.samples, hasLength(paused));

      finish(async, publisher);
    });
  });

  test('正在换到下一首的时候退出：只把上一首那一行标成没在播', () {
    final rec = _Recorder();
    FakeAsync().run((async) {
      player = newPlayer();
      final publisher = newPublisher(rec);
      // open 挂住不回来：播放器停在 loading。
      final gate = Completer<void>();
      backend.beforeOpen = (_) => gate.future;
      unawaited(player.playQueue(['a']));
      async.flushMicrotasks();
      expect(player.status, PlayerStatus.loading);
      expect(rec.samples, isEmpty, reason: 'loading 不写');

      unawaited(publisher.prepareQuit());
      async.flushMicrotasks();
      expect(rec.samples.single.trackId, isNull);
      expect(rec.samples.single.playing, isFalse);
      expect(publisher.lastWrittenAt, rec.now);

      gate.complete();
      async.flushMicrotasks();
      expect(rec.samples, hasLength(1), reason: '收尾之后换曲落定也不写');

      finish(async, publisher);
    });
  });

  test('「播放记录不上传」开着：不写、不安排同步', () {
    final rec = _Recorder()..sharing = false;
    FakeAsync().run((async) {
      player = newPlayer();
      final publisher = newPublisher(rec);
      unawaited(player.playQueue(['a']));
      async.flushMicrotasks();
      backend.tick(9000);
      async.flushMicrotasks();
      async.elapse(const Duration(minutes: 1));
      async.flushMicrotasks();
      unawaited(publisher.prepareQuit());
      async.flushMicrotasks();
      expect(player.status, PlayerStatus.playing);
      expect(rec.samples, isEmpty);
      expect(rec.syncs, 0);
      expect(publisher.lastWrittenAt, 0);

      finish(async, publisher);
    });
  });

  test('写失败不抛、不影响播放；没写进去就不记时刻', () {
    final rec = _Recorder();
    FakeAsync().run((async) {
      player = newPlayer();
      final publisher = newPublisher(rec);
      rec.throwOnWrite = StateError('库正忙');
      unawaited(player.playQueue(['a']));
      async.flushMicrotasks();
      expect(player.status, PlayerStatus.playing);
      expect(publisher.lastWrittenAt, 0);

      // 核心说「曲目不在库里」（applied:false）也不算写过。
      rec.writeOk = false;
      backend.setPlaying(false);
      async.flushMicrotasks();
      expect(publisher.lastWrittenAt, 0);

      rec.writeOk = true;
      backend.setPlaying(true);
      async.flushMicrotasks();
      expect(publisher.lastWrittenAt, rec.now);

      finish(async, publisher);
    });
  });
}
