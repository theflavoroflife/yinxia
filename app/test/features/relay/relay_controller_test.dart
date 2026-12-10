// RelayController（design.md §21.4）对着记下调用的假 RelayStore + 真的 PlayerService
// （假后端），在假时钟里跑：哪些设备可以接力、什么时候提一句、点了接力之后播放器
// 收到什么、退出前推不推最后一轮。卡片里带着记录、读到对端卡片落进行的那一半在
// features/sync/mailbox_engine_test.dart。
//
// 和 relay_publisher_test 同理：都在 FakeAsync.run 里面建、用 flushMicrotasks 代替
// await（原因见那个文件头）。
import 'dart:async';

import 'package:fake_async/fake_async.dart';
import 'package:flutter/foundation.dart' show ChangeNotifier, Listenable;
import 'package:flutter_test/flutter_test.dart';
import 'package:yinxia/features/relay/relay_controller.dart';
import 'package:yinxia/playback/player_service.dart';

import '../../playback/fake_audio_backend.dart';
import 'relay_fakes.dart';

const _minute = Duration(minutes: 1);

const _noticeText = '「手机」正在播放 歌——可以在播放栏里点接力，在这台设备上继续';
const _peer = relayPeer;
typedef _FakeStore = FakeRelayStore;

void main() {
  late FakeAudioBackend backend;
  final players = <PlayerService>[];
  final controllers = <RelayController>[];

  setUp(() => backend = FakeAudioBackend());

  tearDown(() async {
    for (final p in players) {
      p.dispose();
    }
    players.clear();
    controllers.clear();
    await backend.close();
  });

  PlayerService newPlayer() {
    final p = PlayerService(
      backend: backend,
      recordPlay: (_) async {},
      savePosition: (_, __) async {},
      persistSession: (_) async {},
      resolvePath: (id) async => '/music/$id.mp3',
    );
    players.add(p);
    return p;
  }

  /// 给最近建的那个播放器配一个接力控制器（按 5 分钟同步一次算 → 「正在播放」的
  /// 窗口 15 分钟），返回它和它发过的提示。[publishedAt] 是同步引擎「把本机播放
  /// 状态封进卡片的时刻」，[syncNow] 是推一轮，[rounds] 是同步引擎「跑完一轮了」。
  (RelayController, List<RelayNotice>) make(_FakeStore store,
      {bool sharing = true,
      int Function()? publishedAt,
      Future<void> Function()? syncNow,
      Listenable? rounds}) {
    final controller = RelayController(
      store: store,
      player: players.last,
      autoSyncMinutes: () => 5,
      sharing: () => sharing,
      syncSoon: () {},
      syncNow: syncNow,
      relayPublishedAt: publishedAt,
      now: () => store.now,
    );
    controllers.add(controller);
    final notices = <RelayNotice>[];
    controller.notices.listen(notices.add);
    controller.attach(rounds);
    return (controller, notices);
  }

  /// 用例退出 FakeAsync 之前把控制器和播放器都关掉（见文件头）。
  void finish(FakeAsync async) {
    for (final c in controllers) {
      c.dispose();
    }
    for (final p in players) {
      unawaited(p.shutdown());
    }
    async.flushMicrotasks();
  }

  test('列出可以接力的设备；本机没在播时别的设备开始播了提一句，同一段播放只提一次', () {
    final store = _FakeStore();
    FakeAsync().run((async) {
      store.items = [_peer(capturedAt: store.now - 30 * 1000)];
      newPlayer();
      final (controller, notices) = make(store);
      async.flushMicrotasks();
      expect(controller.offers.single.deviceId, 'dev-b');
      expect(controller.offers.single.active, isTrue);
      expect(notices, hasLength(1));
      expect(notices.single.deviceId, 'dev-b');
      expect(notices.single.canTakeover, isTrue);
      expect(notices.single.message, _noticeText);

      // 还是同一段播放：再读一遍也不重复提，界面也不重建。
      var rebuilt = 0;
      controller.addListener(() => rebuilt++);
      unawaited(controller.refresh());
      async.flushMicrotasks();
      expect(notices, hasLength(1));
      expect(rebuilt, 0);

      // 对面停了、过一会儿又接着播：算新的一段，再提一次。
      store.items = [_peer(playing: false, capturedAt: store.now - 1000)];
      unawaited(controller.refresh());
      async.flushMicrotasks();
      expect(controller.offers.single.active, isFalse);
      expect(rebuilt, 1, reason: '「正在播放」变成了「上次播放到」，界面要跟着变');
      expect(notices, hasLength(1));
      store.items = [_peer(capturedAt: store.now - 500)];
      unawaited(controller.refresh());
      async.flushMicrotasks();
      expect(controller.offers.single.active, isTrue);
      expect(notices, hasLength(2));

      // 同步的间隙里表不会变：每分钟拿缓存重算一遍，过了时间窗自己降级（不提示）。
      store.now += 16 * _minute.inMilliseconds;
      async.elapse(_minute);
      expect(controller.offers.single.active, isFalse);
      expect(notices, hasLength(2));

      // 之后又读到它在播的新记录：又算新的一段。
      store.items = [_peer(capturedAt: store.now - 500)];
      unawaited(controller.refresh());
      async.flushMicrotasks();
      expect(notices, hasLength(3));

      // 本机库里没有那首的、被隐藏的设备不列。
      store.items = [
        _peer(deviceId: 'gone', trackId: null, capturedAt: store.now - 500),
        _peer(deviceId: 'hidden', hidden: true, capturedAt: store.now - 500),
      ];
      unawaited(controller.refresh());
      async.flushMicrotasks();
      expect(controller.offers, isEmpty);

      finish(async);
    });
  });

  test('每轮同步跑完（rounds 通知）重读一遍各设备的状态', () {
    final store = _FakeStore();
    FakeAsync().run((async) {
      final rounds = ChangeNotifier();
      newPlayer();
      final (controller, _) = make(store, rounds: rounds);
      async.flushMicrotasks();
      expect(controller.offers, isEmpty);

      store.items = [_peer(playing: false, capturedAt: store.now - 1000)];
      rounds.notifyListeners();
      async.flushMicrotasks();
      expect(controller.offers.single.deviceId, 'dev-b');

      finish(async);
      rounds.dispose();
    });
  });

  test('本机自己在播：按钮照样出现，但不提示', () {
    final store = _FakeStore();
    FakeAsync().run((async) {
      newPlayer();
      final (controller, notices) = make(store);
      async.flushMicrotasks();
      unawaited(players.last.playQueue(['x']));
      async.flushMicrotasks();

      store.items = [_peer(capturedAt: store.now - 1000)];
      unawaited(controller.refresh());
      async.flushMicrotasks();
      expect(controller.offers, hasLength(1), reason: '可以主动去接力');
      expect(notices, isEmpty);

      finish(async);
    });
  });

  test('接力：从对方此刻的位置（按上报时刻外推）接着播，带上对方的队列', () {
    final store = _FakeStore();
    FakeAsync().run((async) {
      store.items = [_peer(positionMs: 30000, capturedAt: store.now - 10000)];
      store.resolves['dev-b'] = (trackId: 'a', queueIds: ['a', 'b']);
      newPlayer();
      final (controller, _) = make(store);
      async.flushMicrotasks();

      unawaited(controller.takeover('dev-b'));
      async.flushMicrotasks();
      expect(backend.opened, ['/music/a.mp3']);
      expect(backend.seeks, [40000], reason: '上报时 30 秒，之后又过了 10 秒');
      expect(players.last.currentId, 'a');
      expect(players.last.queueIds, ['a', 'b']);
      expect(players.last.status, PlayerStatus.playing,
          reason: '接力是接着放，不是停在那里等用户点播放');
      expect(controller.busy, isFalse);
      expect(store.writes.last.playing, isTrue, reason: '本机开始播了，自己那一行照常跟着写');

      finish(async);
    });
  });

  test('「多久以前」按核心的同步时钟算：本机的钟慢了，也不多算它在播的时间', () {
    final store = _FakeStore();
    FakeAsync().run((async) {
      // 核心的同步时钟（store.now）比本机的钟快 10 分钟——别的设备的钟超前时同步
      // 时钟会跟着抬。对方 1 分钟前上报「正在播放，放到 30 秒」。
      final wall = store.now - 10 * _minute.inMilliseconds;
      store.items = [
        _peer(positionMs: 30000, capturedAt: store.now - _minute.inMilliseconds)
      ];
      store.resolves['dev-b'] = (trackId: 'a', queueIds: ['a']);
      newPlayer();
      final controller = RelayController(
        store: store,
        player: players.last,
        autoSyncMinutes: () => 5,
        sharing: () => true,
        syncSoon: () {},
        now: () => wall,
      );
      controllers.add(controller);
      controller.attach(null);
      async.flushMicrotasks();

      // 按本机的钟算，这条记录来自「9 分钟以后」、外推的进度是 0；按同步时钟算，
      // 上报之后又放了 1 分钟。
      unawaited(controller.takeover('dev-b'));
      async.flushMicrotasks();
      expect(backend.seeks, [30000 + _minute.inMilliseconds]);

      // 「正在播放」的时间窗（15 分钟）同理：按同步时钟过了 16 分钟就不算在播了。
      store.items = [
        _peer(capturedAt: store.now - 16 * _minute.inMilliseconds)
      ];
      unawaited(controller.refresh());
      async.flushMicrotasks();
      expect(controller.offers.single.active, isFalse);

      finish(async);
    });
  });

  test('对方那一首已经放到结尾：从队列里的下一首开头播', () {
    final store = _FakeStore();
    FakeAsync().run((async) {
      store.items = [_peer(positionMs: 199500, capturedAt: store.now - 2000)];
      store.resolves['dev-b'] = (trackId: 'a', queueIds: ['a', 'b']);
      newPlayer();
      final (controller, _) = make(store);
      async.flushMicrotasks();

      unawaited(controller.takeover('dev-b'));
      async.flushMicrotasks();
      expect(backend.opened, ['/music/b.mp3']);
      expect(backend.seeks, isEmpty, reason: '下一首从头播');
      expect(players.last.currentId, 'b');
      expect(players.last.status, PlayerStatus.playing);

      finish(async);
    });
  });

  test('本机已经没有对方那一首：接力不了，提示里不带「接力」按钮', () {
    final store = _FakeStore();
    FakeAsync().run((async) {
      // 列出来的时候本机还有这首（所以能列），点了接力的时候已经没有了。
      store.items = [_peer(playing: false, capturedAt: store.now - 1000)];
      newPlayer();
      final (controller, notices) = make(store);
      async.flushMicrotasks();
      expect(controller.offers, hasLength(1));
      expect(notices, isEmpty, reason: '暂停着的不提示');

      unawaited(controller.takeover('dev-b'));
      async.flushMicrotasks();
      expect(notices.single.canTakeover, isFalse);
      expect(notices.single.message, '「手机」上播放的曲目本机已经没有了，接力不了');
      expect(players.last.status, PlayerStatus.idle);
      expect(controller.busy, isFalse);

      // 不认识的设备：什么都不做。
      unawaited(controller.takeover('dev-zzz'));
      async.flushMicrotasks();
      expect(notices, hasLength(1));

      finish(async);
    });
  });

  test('退出前：在播过、或者还有没发出去的播放状态，才推一轮；最多等 5 秒', () {
    final store = _FakeStore();
    FakeAsync().run((async) {
      var publishedAt = 0;
      var syncs = 0;
      var slow = false;
      final hang = Completer<void>();
      Future<void> sync() async {
        syncs++;
        if (slow) await hang.future;
      }

      // 什么都没播过、也没有没发出去的状态：不推（退出不为同步多等）。
      newPlayer();
      final (idle, _) =
          make(store, publishedAt: () => publishedAt, syncNow: sync);
      async.flushMicrotasks();
      unawaited(idle.prepareQuit());
      async.flushMicrotasks();
      unawaited(idle.syncOnQuit());
      async.flushMicrotasks();
      expect(syncs, 0);
      expect(store.writes, isEmpty);

      // 暂停着的，但那一行还没随一轮同步发出去（刚恢复会话）：推一次。
      newPlayer();
      final (paused, _) =
          make(store, publishedAt: () => publishedAt, syncNow: sync);
      async.flushMicrotasks();
      unawaited(players.last.restoreSession('a', 1000));
      async.flushMicrotasks();
      unawaited(paused.prepareQuit());
      async.flushMicrotasks();
      unawaited(paused.syncOnQuit());
      async.flushMicrotasks();
      expect(syncs, 1);

      // 那一行已经发出去了（引擎封进卡片的时刻不早于最后一次写）：不推。
      publishedAt = store.now;
      unawaited(paused.prepareQuit());
      async.flushMicrotasks();
      unawaited(paused.syncOnQuit());
      async.flushMicrotasks();
      expect(syncs, 1);

      // 退出前在播：先把「没在播」写进本机那一行，关掉播放器之后推一轮。
      newPlayer();
      final (playing, _) =
          make(store, publishedAt: () => publishedAt, syncNow: sync);
      async.flushMicrotasks();
      unawaited(players.last.playQueue(['a']));
      async.flushMicrotasks();
      publishedAt = store.now;
      unawaited(playing.prepareQuit());
      async.flushMicrotasks();
      expect(store.writes.last.playing, isFalse, reason: '关播放器之前先写下来');
      expect(players.last.status, PlayerStatus.playing, reason: '这时候播放器还没关');
      unawaited(players.last.shutdown());
      async.flushMicrotasks();
      unawaited(playing.syncOnQuit());
      async.flushMicrotasks();
      expect(syncs, 2);

      // 网速慢：最多等 5 秒，等不到也照常退出。
      slow = true;
      var quitDone = false;
      unawaited(playing.syncOnQuit().then((_) => quitDone = true));
      async.flushMicrotasks();
      expect(quitDone, isFalse);
      async.elapse(kRelayQuitSyncTimeout);
      async.flushMicrotasks();
      expect(quitDone, isTrue);
      expect(syncs, 3);

      finish(async);
    });
  });

  test('「播放记录不上传」开着：本机的播放状态不写，退出时也不为接力推一轮', () {
    final store = _FakeStore();
    FakeAsync().run((async) {
      var syncs = 0;
      newPlayer();
      final (controller, notices) =
          make(store, sharing: false, syncNow: () async => syncs++);
      async.flushMicrotasks();
      unawaited(players.last.playQueue(['a']));
      async.flushMicrotasks();
      unawaited(controller.prepareQuit());
      async.flushMicrotasks();
      unawaited(controller.syncOnQuit());
      async.flushMicrotasks();
      expect(store.writes, isEmpty);
      expect(syncs, 0);
      // 别人的记录照收。
      expect(notices, isEmpty);

      finish(async);
    });
  });
}
