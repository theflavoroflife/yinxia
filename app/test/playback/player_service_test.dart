// §6.3 PlayerService 的状态机用例：全走假后端（audio_backend.dart 的
// 立场注），纯 async，不需要真 DLL。每个用例验证的都是「事件进来 →
// 状态/副作用出去」的反应链，这正是设计里点名要测的部分（§10.2 M3）。
//
// 注意 pumpEventQueue：流事件是异步投递的，驱动一个事件后要泵完微任务
// 队列再断言（testWidgets 里对应 §15.7 陷阱 3 的 runAsync 套路，纯
// async 用例里 pumpEventQueue 就够）。
import 'dart:async';
import 'dart:math' as math;

import 'package:flutter_test/flutter_test.dart';
import 'package:yinxia/playback/audio_backend.dart';
import 'package:yinxia/playback/playback_queue.dart';
import 'package:yinxia/playback/player_service.dart';

import 'fake_audio_backend.dart';

void main() {
  late FakeAudioBackend backend;
  late PlayerService service;

  /// 交叉淡化用的第二个后端：交叉淡化打开之前不会被建出来，所以绝大多数
  /// 用例碰不到它。
  late FakeAudioBackend standby;

  /// 三个持久化桩的记录（recordPlay 只关心 id；另外两个是 (id, ms)）。
  late List<String> recordPlays;
  late List<(String, int)> saved;
  late List<(String, int)> sessions;
  late List<PlaybackSession> sessionSnapshots;
  late List<String> notices;

  /// 解析不到的 id（模拟「曲目刚被移出库」）。
  final missing = <String>{};
  Future<String?> Function(String id)? resolveOverride;
  Future<String?> Function(String id, {required bool interactive})?
      resolveInteractiveOverride;
  Future<void> Function(String id, int ms)? beforeSave;

  setUp(() {
    backend = FakeAudioBackend();
    standby = FakeAudioBackend();
    recordPlays = [];
    saved = [];
    sessions = [];
    sessionSnapshots = [];
    notices = [];
    missing.clear();
    resolveOverride = null;
    resolveInteractiveOverride = null;
    beforeSave = null;
    service = PlayerService(
      backend: backend,
      createStandby: () => standby,
      recordPlay: (id) async => recordPlays.add(id),
      savePosition: (id, ms) async {
        final hook = beforeSave;
        if (hook != null) await hook(id, ms);
        saved.add((id, ms));
      },
      persistSession: (session) async {
        sessions.add((session.trackId, session.positionMs));
        sessionSnapshots.add(session);
      },
      resolvePath: (id) async {
        final hook = resolveOverride;
        if (hook != null) return hook(id);
        return missing.contains(id) ? null : '/music/$id.mp3';
      },
      resolvePathInteractive: (id, {required interactive}) async {
        final withCtx = resolveInteractiveOverride;
        if (withCtx != null) return withCtx(id, interactive: interactive);
        final hook = resolveOverride;
        if (hook != null) return hook(id);
        return missing.contains(id) ? null : '/music/$id.mp3';
      },
    );
    service.notices.listen(notices.add);
  });

  tearDown(() async {
    await service.shutdown();
    service.dispose();
    await backend.close();
    await standby.close();
  });

  Future<void> startPlaying(List<String> ids, {int startIndex = 0}) async {
    await service.playQueue(ids, startIndex: startIndex);
    await pumpEventQueue();
  }

  test('点行入队：→ playing，开始播才记历史', () async {
    await service.playQueue(['a', 'b']);
    expect(backend.opened, ['/music/a.mp3']);

    // playing 事件在 await 链里就能送到（不用再泵）。
    expect(service.status, PlayerStatus.playing);
    expect(service.currentId, 'a');
    expect(recordPlays, ['a']);
    // open 即写 lastSession（切到哪首记哪首，§6.3）。
    expect(sessions, contains(('a', 0)));
  });

  test('从指定行开始（startIndex）', () async {
    await startPlaying(['a', 'b', 'c'], startIndex: 2);
    expect(backend.opened, ['/music/c.mp3']);
    expect(service.queueIds, ['a', 'b', 'c']);
  });

  test('慢断点写入不会阻挡换曲或把旧会话写到新会话后面', () async {
    await startPlaying(['a', 'b']);
    backend.tick(2600);
    await pumpEventQueue();
    final allowSave = Completer<void>();
    beforeSave = (id, _) => id == 'a' ? allowSave.future : Future.value();
    final changing = service.next();
    try {
      await pumpEventQueue();
      expect(backend.opened.last, '/music/b.mp3');
      expect(service.currentId, 'b');
      expect(service.status, PlayerStatus.playing);
      expect(sessions, [('a', 0)]);
    } finally {
      allowSave.complete();
    }
    await changing;
    await pumpEventQueue();
    expect(saved, [('a', 2600)]);
    expect(sessions, [('a', 0), ('a', 2600), ('b', 0)]);
  });

  test('连续两次下一首按顺序推进，旧曲事件不会让队列多跳', () async {
    await startPlaying(['a', 'b', 'c', 'd']);
    final secondPath = Completer<String?>();
    final thirdPath = Completer<String?>();
    resolveOverride = (id) => switch (id) {
          'b' => secondPath.future,
          'c' => thirdPath.future,
          _ => Future.value('/music/$id.mp3'),
        };
    final firstNext = service.next();
    final secondNext = service.next();
    backend
      ..tick(9000)
      ..setPlaying(true)
      ..complete()
      ..fail('stale decoder error');
    try {
      await pumpEventQueue();
      expect(service.currentId, 'c');
      expect(service.status, PlayerStatus.loading);
      expect(service.positionMs, 0);
      expect(notices, isEmpty);
    } finally {
      thirdPath.complete('/music/c.mp3');
      secondPath.complete('/music/b.mp3');
    }
    await Future.wait([firstNext, secondNext]);
    expect(backend.opened, ['/music/a.mp3', '/music/c.mp3']);
    expect(recordPlays, ['a', 'c']);
  });

  test('已开始的旧 open 先结束，期间的事件不归入新曲', () async {
    final allowOpen = Completer<void>();
    backend.beforeOpen =
        (uri) => uri.endsWith('/a.mp3') ? allowOpen.future : Future.value();
    final first = service.playQueue(['a', 'b']);
    late final Future<void> second;
    try {
      await pumpEventQueue();
      second = service.next();
      await pumpEventQueue();
      expect(service.currentId, 'b');
      expect(backend.opened, ['/music/a.mp3']);
    } finally {
      allowOpen.complete();
    }
    await Future.wait([first, second]);
    expect(backend.opened, ['/music/a.mp3', '/music/b.mp3']);
    expect(recordPlays, ['b']);
  });

  test('恢复断点的 seek 结束后才打开新曲，旧恢复不会让新曲暂停', () async {
    final allowSeek = Completer<void>();
    backend.beforeSeek = (_) => allowSeek.future;
    final restoring = service.restoreSession('a', 4500);
    late final Future<void> switching;
    try {
      await pumpEventQueue();
      expect(backend.seeks, [4500]);
      switching = service.playQueue(['b']);
      await pumpEventQueue();
      expect(service.currentId, 'b');
      expect(backend.opened, ['/music/a.mp3']);
    } finally {
      allowSeek.complete();
    }
    await Future.wait([restoring, switching]);
    expect(service.status, PlayerStatus.playing);
    expect(service.positionMs, 0);
    expect(backend.opened, ['/music/a.mp3', '/music/b.mp3']);
  });

  test('失败后点播放重新解析当前曲目', () async {
    missing.add('a');
    await startPlaying(['a']);
    expect(service.status, PlayerStatus.error);

    missing.remove('a');
    await service.toggle();
    expect(backend.opened, ['/music/a.mp3']);
    expect(service.status, PlayerStatus.playing);
  });

  test('解析路径抛 PlaybackAuthRequiredException：停在 idle 提示登录，不自动跳下一首', () async {
    var resolveCalls = 0;
    resolveOverride = (id) async {
      resolveCalls++;
      throw const PlaybackAuthRequiredException('请先登录 Google Drive 以播放云端曲目');
    };
    final notices = <String>[];
    final sub = service.notices.listen(notices.add);
    addTearDown(sub.cancel);

    await service.playQueue(['a', 'b', 'c']);
    await pumpEventQueue();

    expect(resolveCalls, 1);
    expect(service.currentId, 'a');
    expect(service.status, PlayerStatus.idle);
    expect(backend.opened, isEmpty);
    expect(notices, ['请先登录 Google Drive 以播放云端曲目']);
  });

  test('登录失效方案 A：自动连播、下一首、上一首与「播放全部」静默跳过未缓存歌，只播可播放曲目', () async {
    final cached = <String>{'a', 'd'};
    final interactiveCalls = <String>[];
    resolveInteractiveOverride = (id, {required interactive}) async {
      if (interactive) interactiveCalls.add(id);
      if (cached.contains(id)) return '/cached/$id.flac';
      throw const PlaybackAuthRequiredException(
        '请先登录 Google Drive 以播放云端曲目',
        skippable: true,
      );
    };

    // 1. 「播放全部」（skipUnavailable: true）：b/c 未缓存，应从首首未缓存自动跳到 d，且绝不触发交互弹窗。
    await service.playQueue(['b', 'c', 'd', 'e', 'a'], skipUnavailable: true);
    await pumpEventQueue();
    expect(interactiveCalls, isEmpty);
    expect(service.currentId, 'd');
    expect(service.status, PlayerStatus.playing);
    expect(backend.opened, ['/cached/d.flac']);
    expect(notices, isEmpty);

    // 2. 自动播完进入下一首：跳过未缓存的 e，直接播放已缓存的 a，不弹窗也不刷报错。
    backend.complete();
    await pumpEventQueue();
    expect(interactiveCalls, isEmpty);
    expect(service.currentId, 'a');
    expect(service.status, PlayerStatus.playing);
    expect(backend.opened, ['/cached/d.flac', '/cached/a.flac']);
    expect(notices, isEmpty);

    // 3. 点「上一首」：跳过未缓存的 e，直接回到已缓存的 d，不弹窗。
    await service.previous();
    await pumpEventQueue();
    expect(interactiveCalls, isEmpty);
    expect(service.currentId, 'd');
    expect(service.status, PlayerStatus.playing);
    expect(notices, isEmpty);

    // 4. 用户主动点播未缓存单曲 b（默认 skipUnavailable: false）：触发 interactive == true，取消后停住不连跳。
    await service.playQueue(['b', 'c', 'd'], startIndex: 0);
    await pumpEventQueue();
    expect(interactiveCalls, ['b']);
    expect(service.currentId, 'b');
    expect(service.status, PlayerStatus.idle);
    expect(notices, ['请先登录 Google Drive 以播放云端曲目']);
  });

  test('登录失效方案 A：整份队列无一首已缓存时（含列表循环）不死循环，停在 idle 并只给一次提示', () async {
    var resolveCount = 0;
    resolveInteractiveOverride = (id, {required interactive}) async {
      resolveCount++;
      expect(interactive, isFalse);
      throw const PlaybackAuthRequiredException(
        '请先登录 Google Drive 以播放云端曲目',
        skippable: true,
      );
    };

    service.setMode(PlayMode.repeatAll);
    await service.playQueue(['u1', 'u2', 'u3'], skipUnavailable: true);
    await pumpEventQueue();

    expect(resolveCount, 3);
    expect(service.status, PlayerStatus.idle);
    expect(backend.opened, isEmpty);
    expect(notices, ['登录已失效，当前播放列表中没有已缓存或可播放的歌曲']);
  });

  test('退出不等待读路径，已取消的打开不会触碰后端', () async {
    final delayedPath = Completer<String?>();
    resolveOverride = (_) => delayedPath.future;
    final opening = service.playQueue(['a']);
    await service.shutdown();
    delayedPath.complete('/music/a.mp3');
    await opening;
    await service.playQueue(['b']);
    expect(backend.opened, isEmpty);
    expect(backend.disposeCount, 1);
  });

  test('并发退出等待断点写完，且只关闭一次后端', () async {
    await startPlaying(['a']);
    backend.tick(3000);
    await pumpEventQueue();
    final allowSave = Completer<void>();
    beforeSave = (_, __) => allowSave.future;
    final first = service.shutdown();
    try {
      expect(service.shutdown(), same(first));
      backend
        ..tick(8000)
        ..complete();
      await pumpEventQueue();
      expect(backend.disposeCount, 0);
    } finally {
      allowSave.complete();
    }
    await first;
    expect(saved, [('a', 3000)]);
    expect(sessions.last, ('a', 3000));
    expect(backend.disposeCount, 1);
  });

  test('toggle：暂停写断点，再按继续', () async {
    backend.tick(3000);
    await pumpEventQueue();
    await startPlaying(['a']);
    backend.tick(3000);
    await pumpEventQueue();

    await service.toggle(); // playing → pause（真后端回报 playing=false）。
    await pumpEventQueue();
    expect(service.status, PlayerStatus.paused);
    expect(saved, contains(('a', 3000)));

    await service.toggle();
    await pumpEventQueue();
    expect(service.status, PlayerStatus.playing);
  });

  test('上一首 3 秒规则：>3s 回本曲开头，≤3s 退一首', () async {
    await startPlaying(['a', 'b'], startIndex: 1);

    // 超过 3 秒：回本曲开头，不换曲。
    backend.tick(4000);
    await pumpEventQueue();
    await service.previous();
    expect(service.currentId, 'b');
    expect(backend.seeks, contains(0));
    expect(backend.opened, ['/music/b.mp3']); // 没有新 open。

    // 3 秒以内：真退到上一首。
    backend.tick(1000);
    await pumpEventQueue();
    await service.previous();
    expect(service.currentId, 'a');
    expect(backend.opened, ['/music/b.mp3', '/music/a.mp3']);
  });

  test('手动 next 穿透单曲循环；自然播完重播本曲', () async {
    service.setMode(PlayMode.repeatOne);
    await startPlaying(['a', 'b']);

    // 自然播完（completed 事件）：重播本曲。
    backend.complete();
    await pumpEventQueue();
    expect(service.currentId, 'a');
    expect(backend.opened, ['/music/a.mp3', '/music/a.mp3']);
    expect(service.status, PlayerStatus.playing);

    // 手动 ⏭：单曲循环拦不住（§6.3 模式语义）。
    await service.next();
    await pumpEventQueue();
    expect(service.currentId, 'b');
  });

  test('sequential 自然播完即停 → idle，进度清零', () async {
    await startPlaying(['a']);
    backend.tick(9000);
    await pumpEventQueue();

    backend.complete();
    await pumpEventQueue();
    expect(service.status, PlayerStatus.idle);
    expect(service.positionMs, 0);
    expect(service.durationMs, 0);
    // 停下之前把断点落了（切歌即写，§6.3）。
    expect(saved, contains(('a', 9000)));
    await service.shutdown();
    expect(sessions.last, ('a', 9000));
  });

  test('进度每 5 秒落一次库', () async {
    await startPlaying(['a']);

    for (final ms in [1000, 2500, 4999]) {
      backend.tick(ms);
      await pumpEventQueue();
    }
    expect(saved.where((e) => e.$1 == 'a'), isEmpty);

    backend.tick(5000);
    await pumpEventQueue();
    expect(saved.where((e) => e.$1 == 'a'), [('a', 5000)]);

    backend.tick(7000); // 距上次 2s：不写。
    await pumpEventQueue();
    backend.tick(10000); // 距上次 5s：写。
    await pumpEventQueue();
    expect(
      saved.where((e) => e.$1 == 'a'),
      [('a', 5000), ('a', 10000)],
    );
  });

  test('曲目不在库里（resolvePath → null）：通知 + 自动下一首', () async {
    missing.add('a');
    await startPlaying(['a', 'b']);
    expect(backend.opened, ['/music/b.mp3']);
    expect(service.currentId, 'b');
    expect(notices, hasLength(1));
    expect(notices.single, contains('无法播放 a'));
  });

  test('open 抛异常：同样跳下一首', () async {
    backend.throwOnOpen = StateError('拉不开文件');
    await startPlaying(['a', 'b']);
    // 失败的那次尝试也在 opened 里——它真实发生过。
    expect(backend.opened, ['/music/a.mp3', '/music/b.mp3']);
    expect(notices.single, contains('拉不开文件'));
  });

  test('open 失败发在 errors 流上（media_kit 的形态）：照样跳', () async {
    backend.errorOnOpen = 'no such file';
    await startPlaying(['a', 'b']);
    expect(backend.opened, ['/music/a.mp3', '/music/b.mp3']);
    expect(notices.single, contains('no such file'));
  });

  test('open 返回后仍在 loading 时才异步报错（网页 <audio> 形态）：不卡死，报错并跳下一首', () async {
    backend.deferPlayEvent = true;
    await service.playQueue(['a', 'b']);
    await pumpEventQueue();
    expect(service.status, PlayerStatus.loading);
    expect(backend.opened, ['/music/a.mp3']);

    // 模拟浏览器稍后收到网络 / 解码错误：此时 _openUriResolved 已退出。
    backend.deferPlayEvent = false;
    backend.fail('网络错误');
    await pumpEventQueue();
    expect(backend.opened, ['/music/a.mp3', '/music/b.mp3']);
    expect(service.currentId, 'b');
    expect(service.status, PlayerStatus.playing);
    expect(notices.single, contains('网络错误'));
  });

  test('连环失败跳到队列尽头，停在 error', () async {
    missing.addAll(['a', 'b']);
    await service.playQueue(['a', 'b']);
    await pumpEventQueue();
    expect(backend.opened, isEmpty);
    expect(service.status, PlayerStatus.error);
    expect(notices, hasLength(1));
  });

  test('循环模式下整队都坏：停在 error，不无限跳，只报一条', () async {
    for (final mode in [PlayMode.repeatAll, PlayMode.shuffle]) {
      service.setMode(mode);
      notices.clear();
      missing.addAll(['a', 'b', 'c']);
      await service.playQueue(['a', 'b', 'c']);
      await pumpEventQueue();
      expect(service.status, PlayerStatus.error, reason: '$mode');
      expect(notices, hasLength(1), reason: '$mode');
    }
    expect(backend.opened, isEmpty);
  });

  test('open 失败（errors 流）不记历史', () async {
    backend.errorOnOpen = 'no such file';
    await startPlaying(['a', 'b']);
    expect(recordPlays, ['b']);
  });

  test('一次解码失败连发多条 error：只跳一首', () async {
    await startPlaying(['a', 'b', 'c']);
    backend
      ..fail('decode error')
      ..fail('decode error')
      ..fail('decode error');
    await pumpEventQueue();
    expect(backend.opened, ['/music/a.mp3', '/music/b.mp3']);
    expect(service.currentId, 'b');
    expect(notices, hasLength(1));
  });

  test('播放中途解码错误：通知 + 自动下一首', () async {
    await startPlaying(['a', 'b']);
    backend.fail('decode error');
    await pumpEventQueue();
    expect(backend.opened, ['/music/a.mp3', '/music/b.mp3']);
    expect(notices.single, contains('decode error'));
    expect(service.status, isNot(PlayerStatus.error)); // b 接上了。
  });

  test('切歌时立即写断点和 lastSession', () async {
    await startPlaying(['a', 'b']);
    backend.tick(3000);
    await pumpEventQueue();

    await service.next();
    await pumpEventQueue();
    expect(saved, contains(('a', 3000)));
    expect(sessions, contains(('a', 3000)));
    // 新曲 open 即记 lastSession 归零。
    expect(sessions, contains(('b', 0)));
  });

  test('上一首：断点记在当前曲头上，不是上一首', () async {
    await startPlaying(['a', 'b'], startIndex: 1);
    backend.tick(2000);
    await pumpEventQueue();

    await service.previous(); // ≤3s：真退一首。
    await pumpEventQueue();
    expect(service.currentId, 'a');
    expect(saved, contains(('b', 2000)));
    expect(saved, isNot(contains(('a', 2000))));
  });

  test('sequential 播完停下后按 ▶：从队首重来', () async {
    await startPlaying(['a', 'b']);
    await service.next();
    await pumpEventQueue();
    backend.complete();
    await pumpEventQueue();
    expect(service.status, PlayerStatus.idle);

    await service.toggle();
    await pumpEventQueue();
    expect(service.currentId, 'a');
    expect(backend.opened.last, '/music/a.mp3');
    expect(service.status, PlayerStatus.playing);
  });

  test('拖进度条过程中（persist: false）不落盘，松手才落', () async {
    await startPlaying(['a']);
    saved.clear();
    sessions.clear();

    await service.seek(1000, persist: false);
    await service.seek(1500, persist: false);
    expect(backend.seeks, [1000, 1500]);
    expect(saved, isEmpty);
    expect(sessions, isEmpty);

    await service.seek(2000);
    expect(saved, [('a', 2000)]);
    expect(sessions, [('a', 2000)]);
  });

  test('5 秒节流的进度也写 lastSession（强杀后能恢复到附近）', () async {
    await startPlaying(['a']);
    backend.tick(5000);
    await pumpEventQueue();
    expect(sessions, contains(('a', 5000)));
  });

  test('恢复会话：停在断点、不自动播、不记历史', () async {
    await service.restoreSession('a', 42000);
    await pumpEventQueue();
    expect(service.status, PlayerStatus.paused);
    expect(service.currentId, 'a');
    expect(backend.opened, ['/music/a.mp3']);
    expect(backend.seeks, [42000]);
    expect(recordPlays, isEmpty);
    // 暂停态 seek 完 media_kit 不一定回报位置：先记上，进度条别停在 0。
    expect(service.positionMs, 42000);
    // 打开时落的 lastSession 带断点：没播就被强杀也不丢。
    expect(sessions, contains(('a', 42000)));
    expect(sessions, isNot(contains(('a', 0))));
  });

  test('恢复列表循环后从原队列位置前进，播到末尾回到第一首', () async {
    service.setMode(PlayMode.repeatAll);
    await service.restoreSession('a', 42000,
        queueIds: ['a', 'b', 'a', 'c'], queueIndex: 2);
    await pumpEventQueue();
    expect(service.status, PlayerStatus.paused);
    expect(sessionSnapshots.last.queueIds, ['a', 'b', 'a', 'c']);
    expect(sessionSnapshots.last.queueIndex, 2);

    await service.toggle();
    await pumpEventQueue();
    backend.complete();
    await pumpEventQueue();
    expect(service.currentId, 'c');
    expect(sessionSnapshots.last.queueIndex, 3);

    backend.complete();
    await pumpEventQueue();
    expect(service.currentId, 'a');
    expect(sessionSnapshots.last.queueIndex, 0);
  });

  test('恢复队列时跳过已移出的曲目并保持暂停', () async {
    service.setMode(PlayMode.repeatAll);
    missing.add('a');
    await service.restoreSession('a', 42000,
        queueIds: ['a', 'b'], queueIndex: 0);
    await pumpEventQueue();
    expect(service.status, PlayerStatus.paused);
    expect(service.currentId, 'b');
    expect(backend.seeks, isEmpty);
    expect(recordPlays, isEmpty);
  });

  test('音量曲线：PC（libmpv）与网页（<audio>）输出同一份 v^1.5 振幅，50% 清晰可闻', () {
    expect(volumeControlToAmplitude(0.0), 0.0);
    expect(volumeControlToAmplitude(1.0), 1.0);
    expect(volumeControlToAmplitude(0.5), closeTo(0.3536, 0.001));
    expect(volumeControlToAmplitude(0.25), closeTo(0.125, 0.001));

    // libmpv 把收到的百分比按三次曲线换算成增益，校验两端振幅严格一致。
    for (final v in [0.0, 0.1, 0.25, 0.5, 0.75, 1.0]) {
      final mpvPct = volumeControlToMpvPercent(v);
      final mpvGain = math.pow(mpvPct / 100.0, 3).toDouble();
      expect(mpvGain, closeTo(volumeControlToAmplitude(v), 1e-9),
          reason: 'v=$v');
      expect(amplitudeToVolumeControl(volumeControlToAmplitude(v)),
          closeTo(v, 1e-9));
    }
  });

  test('音量：中低档直接传给后端，越界钳到静音和满音量', () async {
    for (final (input, expected) in [
      (-1.0, 0.0),
      (0.25, 0.25),
      (0.5, 0.5),
      (2.0, 1.0)
    ]) {
      await service.setVolume(input);
      expect(service.volume, expected);
      expect(backend.lastVolumeLinear, expected);
    }
  });

  test('倍速：转给后端，夹在 0.5–2.0（FR-5.3）', () async {
    expect(service.rate, 1.0);
    await service.setRate(1.5);
    expect(service.rate, 1.5);
    expect(backend.lastRate, 1.5);

    await service.setRate(3); // 越界钳制。
    expect(service.rate, 2.0);
    expect(backend.lastRate, 2.0);
    await service.setRate(0.1);
    expect(backend.lastRate, 0.5);
  });

  test('试听：走流地址，清队列、不记历史', () async {
    await service.playStream('http://example.com/preview.mp3');
    await pumpEventQueue();
    expect(backend.opened, ['http://example.com/preview.mp3']);
    expect(service.queueIds, isEmpty);
    expect(recordPlays, isEmpty);

    // 流播完：队列是空的，停回 idle（不会跳回本地库）。
    backend.complete();
    await pumpEventQueue();
    expect(service.status, PlayerStatus.idle);
  });

// ---- 淡入淡出（FR-5.7）：音量斜坡，用户音量不变 ----

  group('淡入淡出', () {
    test('缺省关：开播前后都直接使用用户音量', () async {
      await service.setVolume(0.5); // provider 构造时就会接上用户音量
      await startPlaying(['a']);
      expect(backend.lastVolumeLinear, 0.5);
      await Future<void>.delayed(const Duration(milliseconds: 120));
      expect(backend.lastVolumeLinear, 0.5);
    });

    test('开着：开始出声时从 0 淡入，600ms 后到满；用户音量不动', () async {
      await service.setFade(true);
      await startPlaying(['a']);
      expect(backend.volumesAtOpen, [0.0]);
      expect(backend.lastVolumeLinear, 0.0);
      await Future<void>.delayed(const Duration(milliseconds: 250));
      final midway = backend.lastVolumeLinear!;
      expect(midway, greaterThan(0.0));
      expect(midway, lessThan(1.0));
      await Future<void>.delayed(const Duration(milliseconds: 600));
      expect(backend.lastVolumeLinear!, greaterThan(0.98));
      // 斜坡只动后端：service.volume 还是用户设的。
      expect(service.volume, 1.0);

      // 播放中关掉：立刻回满音量。
      await service.setFade(false);
      expect(backend.lastVolumeLinear, 1.0);
    });

    test('手动暂停先降低音量，继续时从静音开始，并保留音量设置', () async {
      await service.setVolume(0.5);
      await service.setFade(true);
      await startPlaying(['a', 'b']);
      await Future<void>.delayed(const Duration(milliseconds: 700));
      expect(backend.lastVolumeLinear, 0.5);

      final paused = service.toggle();
      await Future<void>.delayed(const Duration(milliseconds: 80));
      expect(backend.volumesAtPause, isEmpty);
      expect(backend.lastVolumeLinear!, inExclusiveRange(0.0, 0.5));
      await paused;
      await pumpEventQueue();
      expect(backend.volumesAtPause, [0.0]);
      expect(service.status, PlayerStatus.paused);

      await service.toggle();
      expect(backend.volumesAtPlay, [0.0]);
      expect(service.volume, 0.5);
      expect(service.currentId, 'a');
    });

    test('暂停淡出期间切歌，旧暂停不会停住新曲', () async {
      await service.setFade(true);
      await startPlaying(['a', 'b']);
      await Future<void>.delayed(const Duration(milliseconds: 250));

      final paused = service.toggle();
      await Future<void>.delayed(const Duration(milliseconds: 35));
      await service.next();
      await paused;
      await pumpEventQueue();
      expect(backend.volumesAtPause, isEmpty);
      expect(backend.volumesAtOpen, [0.0, 0.0]);
      expect(service.currentId, 'b');
      expect(service.status, PlayerStatus.playing);
    });

    test('退出时先把在播曲目的音量降到零，再释放后端', () async {
      await service.setFade(true);
      await startPlaying(['a']);
      await Future<void>.delayed(const Duration(milliseconds: 250));
      expect(backend.lastVolumeLinear!, greaterThan(0));

      await service.shutdown();
      expect(backend.volumeAtDispose, 0.0);
    });

    test('快进到结尾 1.5s 内：按剩余时间淡出到 0', () async {
      await service.setFade(true);
      await startPlaying(['a']);
      await Future<void>.delayed(const Duration(milliseconds: 700));
      backend.tick(200000 - 750);
      await pumpEventQueue();
      expect(backend.lastVolumeLinear, closeTo(0.5, 0.06));
      backend.tick(200000 - 150);
      await pumpEventQueue();
      // 斜坡表 33ms 一跳，等它跑一拍。
      await Future<void>.delayed(const Duration(milliseconds: 60));
      expect(backend.lastVolumeLinear!, lessThan(0.15));
      // 暂停：斜坡停在当前值，不再变。
      backend.setPlaying(false);
      await pumpEventQueue();
      final held = backend.lastVolumeLinear;
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(backend.lastVolumeLinear, held);
      // 恢复：从 0 重新淡入（位置还在淡出区，所以不会回到满）。
      backend.setPlaying(true);
      await pumpEventQueue();
      expect(backend.lastVolumeLinear, 0.0);
    });

    test('太短的曲子不淡出（不然整首都在斜坡上）', () async {
      final short = FakeAudioBackend(trackDurationMs: 3000);
      final s = PlayerService(
        backend: short,
        recordPlay: (_) async {},
        savePosition: (_, __) async {},
        persistSession: (_) async {},
        resolvePath: (id) async => '/music/$id.mp3',
      );
      await s.setFade(true);
      await s.playQueue(['a']);
      await pumpEventQueue();
      await Future<void>.delayed(const Duration(milliseconds: 700));
      expect(short.lastVolumeLinear!, greaterThan(0.98));
      short.tick(2999);
      await pumpEventQueue();
      expect(short.lastVolumeLinear!, greaterThan(0.98));
      s.dispose();
    });
  });

// ---- 交叉淡化（FR-5.7）：两首叠着放，两个后端轮流当「当前」 ----

  group('交叉淡化', () {
    /// 假后端的曲子都是 200000ms。交叉淡化设 1 秒：离结尾 4 秒内预载
    /// （1 秒 + 3 秒提前量），最后 1 秒内换位。
    const preloadAt = 200000 - 3500;
    const blendAt = 200000 - 800;

    Future<void> startCrossfading(List<String> ids,
        {int startIndex = 0}) async {
      await service.setCrossfade(1);
      await startPlaying(ids, startIndex: startIndex);
    }

    /// 等到条件成立（最多 5 秒）。斜坡靠 33ms 的定时器一格一格走，整套
    /// 用例并行跑、机器忙的时候一格会晚到——「叠完了没有」要看状态，别数着
    /// 毫秒等。
    Future<void> until(bool Function() done) async {
      final deadline = DateTime.now().add(const Duration(seconds: 5));
      while (!done() && DateTime.now().isBefore(deadline)) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
    }

    test('快完时把下一首静着打开在第二个后端上；进了窗口换位，两条等功率斜坡一升一降', () async {
      await service.setVolume(0.8);
      await startCrossfading(['a', 'b', 'c']);

      backend.tick(preloadAt);
      await pumpEventQueue();
      expect(standby.opened, ['/music/b.mp3']);
      expect(standby.volumesAtOpen, [0.0]); // 静着打开
      expect(standby.volumesAtPlay, isEmpty); // 还没播
      expect(service.currentId, 'a');
      expect(backend.lastVolumeLinear, 0.8); // 旧曲不受影响

      backend.tick(blendAt);
      await pumpEventQueue();
      expect(service.currentId, 'b');
      expect(service.status, PlayerStatus.playing);
      expect(service.durationMs, 200000); // 用预载时拿到的时长，不用等
      expect(standby.volumesAtPlay, [0.0]); // 新曲从 0 起
      expect(backend.lastVolumeLinear, 0.8); // 旧曲保持原音量
      expect(recordPlays, ['a', 'b']);
      expect(sessions, contains(('b', 0)));

      // 叠到一半：两个都在响。等功率——控制值按 v^1.5 映射到振幅，两条曲线的
      // 振幅平方和（即 (control)^3 之和）不变（线性交叉的话这里会塌下去）。
      await Future<void>.delayed(const Duration(milliseconds: 380));
      final incoming = standby.lastVolumeLinear!;
      final outgoing = backend.lastVolumeLinear!;
      expect(incoming, inExclusiveRange(0.0, 0.8));
      expect(outgoing, inExclusiveRange(0.0, 0.8));
      final power = math.pow(incoming / 0.8, 3) + math.pow(outgoing / 0.8, 3);
      expect(power, closeTo(1.0, 0.2));

      // 叠完：新曲满音量，旧曲停下（旧曲那次的播完不会再触发跳下一首）。
      await until(() => backend.volumesAtPause.isNotEmpty);
      expect(standby.lastVolumeLinear, 0.8);
      expect(backend.lastVolumeLinear, 0.0);
      expect(backend.volumesAtPause, hasLength(1));
      expect(standby.volumesAtPause, isEmpty);
      expect(service.currentId, 'b');
      expect(service.status, PlayerStatus.playing);
    });

    test('旧曲在叠的过程中就播完：新曲在很短一段里补到满音量，不去动旧曲，不算「该跳下一首」', () async {
      await startCrossfading(['a', 'b', 'c']);
      backend.tick(blendAt);
      await pumpEventQueue();
      expect(service.currentId, 'b');
      await Future<void>.delayed(const Duration(milliseconds: 100));
      final before = standby.lastVolumeLinear!;

      backend.complete();
      await pumpEventQueue();
      // libmpv 报「播完」时缓冲里可能还有一点尾巴：这一刻不去暂停旧曲；
      // 新曲也不突然跳到满音量。
      expect(backend.volumesAtPause, isEmpty);
      expect(standby.lastVolumeLinear, before);
      expect(service.currentId, 'b');
      expect(service.status, PlayerStatus.playing);

      await until(() => (standby.lastVolumeLinear ?? 0) > before);

      await until(() => standby.lastVolumeLinear == 1.0);
      expect(service.currentId, 'b');
      expect(service.status, PlayerStatus.playing);
      expect(standby.opened, ['/music/b.mp3']);
      expect(backend.volumesAtPause, isEmpty); // 它已经自己停了
    });

    test('旧曲到斜坡快走完时才播完：直接收场，不再起一小段', () async {
      await startCrossfading(['a', 'b', 'c']);
      backend.tick(blendAt);
      await pumpEventQueue();
      // 等斜坡走到只剩两三格（新曲 99.8% 以上）。
      await until(() => (standby.lastVolumeLinear ?? 0) >= 0.998);

      backend.complete();
      await pumpEventQueue();
      expect(standby.lastVolumeLinear, 1.0);
      expect(service.currentId, 'b');
      expect(service.status, PlayerStatus.playing);
    });

    test('两个后端轮流当「当前」：第二次交叉淡化开回最初那个后端', () async {
      service.setMode(PlayMode.repeatAll);
      await startCrossfading(['a', 'b', 'c']);
      backend.tick(blendAt);
      await pumpEventQueue();
      expect(service.currentId, 'b'); // 现在是第二个后端在出声

      await until(() => backend.volumesAtPause.isNotEmpty); // 第一次叠完
      standby.tick(blendAt); // b 快完了，队列顺序 b → c
      await pumpEventQueue();
      expect(service.currentId, 'c');
      expect(backend.opened, ['/music/a.mp3', '/music/c.mp3']); // 开回了第一个
      await until(() => standby.volumesAtPause.isNotEmpty); // 第二次也叠完
      expect(backend.lastVolumeLinear, 1.0);
      expect(standby.lastVolumeLinear, 0.0);
      expect(standby.volumesAtPause, hasLength(1));

      // 退出：两个后端各释放一次（换过位之后当前出声的就是第二个后端）。
      await service.shutdown();
      expect(backend.disposeCount, 1);
      expect(standby.disposeCount, 1);
    });

    test('单曲循环、顺序播放的末曲：没有可叠的下一首，不预载，照常收尾', () async {
      await startCrossfading(['a', 'b'], startIndex: 1);
      backend.tick(preloadAt);
      await pumpEventQueue();
      expect(standby.opened, isEmpty);
      backend.complete();
      await pumpEventQueue();
      expect(service.status, PlayerStatus.idle); // 和没开交叉淡化一样

      service.setMode(PlayMode.repeatOne);
      await service.playQueue(['a', 'b']);
      await pumpEventQueue();
      backend.tick(preloadAt);
      await pumpEventQueue();
      expect(standby.opened, isEmpty);
      backend.complete();
      await pumpEventQueue();
      expect(service.currentId, 'a'); // 单曲循环：重播本曲
      expect(backend.opened, ['/music/b.mp3', '/music/a.mp3', '/music/a.mp3']);
    });

    test('预载的下一首打不开：这份预载作废，旧曲播完时照常报错并跳过它', () async {
      await startCrossfading(['a', 'b', 'c']);
      standby.errorOnOpen = 'nope';
      backend.errorOnOpen = 'nope'; // 换哪个后端打不开都是打不开
      backend.tick(preloadAt);
      await pumpEventQueue();
      expect(standby.opened, ['/music/b.mp3']);
      expect(notices, isEmpty); // 这会儿不打扰，旧曲接着放

      backend.tick(blendAt);
      await pumpEventQueue();
      expect(service.currentId, 'a'); // 没有换位

      backend.complete();
      await pumpEventQueue();
      expect(notices.single, contains('无法播放 b'));
      expect(service.currentId, 'c');
      // 走的是原来的切歌路径：开在最初那个后端上。
      expect(backend.opened, ['/music/a.mp3', '/music/b.mp3', '/music/c.mp3']);
      expect(service.status, PlayerStatus.playing);
    });

    test('预载之后改成单曲循环：这份预载作废，播完重播本曲', () async {
      await startCrossfading(['a', 'b', 'c']);
      backend.tick(preloadAt);
      await pumpEventQueue();
      service.setMode(PlayMode.repeatOne);
      backend.tick(blendAt);
      await pumpEventQueue();
      expect(service.currentId, 'a');
      expect(standby.volumesAtPause, hasLength(1)); // 预载的那首卸掉了
      backend.complete();
      await pumpEventQueue();
      expect(service.currentId, 'a');
    });

    test('预载之后又往回拖出老远：预载的那份卸掉，快完时重新预载', () async {
      await startCrossfading(['a', 'b', 'c']);
      backend.tick(preloadAt);
      await pumpEventQueue();
      expect(standby.opened, hasLength(1));

      backend.tick(100000);
      await pumpEventQueue();
      expect(standby.volumesAtPause, hasLength(1));
      expect(service.currentId, 'a');

      backend.tick(preloadAt);
      await pumpEventQueue();
      expect(standby.opened, ['/music/b.mp3', '/music/b.mp3']);
    });

    test('叠着的时候暂停：两首一起停；继续播放只放新曲', () async {
      await startCrossfading(['a', 'b']);
      backend.tick(blendAt);
      await pumpEventQueue();
      expect(service.currentId, 'b');

      await service.toggle();
      await pumpEventQueue();
      expect(service.status, PlayerStatus.paused);
      expect(backend.volumesAtPause, hasLength(1)); // 旧曲也停了
      expect(standby.volumesAtPause, hasLength(1));

      await service.toggle();
      await pumpEventQueue();
      expect(service.status, PlayerStatus.playing);
      expect(service.currentId, 'b');
      // 淡入淡出关着：继续播放时新曲直接是满音量（暂停时为了给旧曲收尾
      // 淡出过，这里要放回来）。
      expect(standby.lastVolumeLinear, 1.0);
      await Future<void>.delayed(const Duration(milliseconds: 250));
      expect(backend.volumesAtPause, hasLength(1)); // 旧曲没有再回来
      expect(standby.opened, ['/music/b.mp3']); // 新曲也没有重新打开
    });

    test('叠着的时候手动下一首：旧曲停下，下一首开在当前出声的后端上', () async {
      await startCrossfading(['a', 'b', 'c']);
      backend.tick(blendAt);
      await pumpEventQueue();
      expect(service.currentId, 'b');

      await service.next();
      await pumpEventQueue();
      expect(service.currentId, 'c');
      expect(service.status, PlayerStatus.playing);
      expect(standby.opened, ['/music/b.mp3', '/music/c.mp3']);
      expect(standby.lastVolumeLinear, 1.0);
      expect(backend.volumesAtPause, hasLength(1)); // 旧曲 a 停了
    });

    test('关掉交叉淡化：只预载的那份卸掉，之后走原来的切歌路径', () async {
      await startCrossfading(['a', 'b', 'c']);
      backend.tick(preloadAt);
      await pumpEventQueue();
      expect(standby.opened, hasLength(1));

      await service.setCrossfade(0);
      expect(standby.volumesAtPause, hasLength(1));
      backend.tick(blendAt);
      await pumpEventQueue();
      expect(service.currentId, 'a'); // 不再换位
      backend.complete();
      await pumpEventQueue();
      expect(service.currentId, 'b');
      expect(backend.opened.last, '/music/b.mp3');
    });

    test('正叠着的时候关掉交叉淡化：新曲马上回满音量，旧曲停', () async {
      await startCrossfading(['a', 'b', 'c']);
      backend.tick(preloadAt);
      await pumpEventQueue();
      backend.tick(blendAt);
      await pumpEventQueue();
      expect(service.currentId, 'b');
      expect(standby.lastVolumeLinear, 0.0);

      await service.setCrossfade(0);
      expect(standby.lastVolumeLinear, 1.0);
      expect(backend.lastVolumeLinear, 0.0);
      expect(backend.volumesAtPause, hasLength(1));
      await Future<void>.delayed(const Duration(milliseconds: 150));
      expect(service.currentId, 'b');
      expect(service.status, PlayerStatus.playing);
    });

    test('叠着的时候拖音量：两首一起变', () async {
      await service.setVolume(0.8);
      await startCrossfading(['a', 'b']);
      backend.tick(blendAt);
      await pumpEventQueue();

      await Future<void>.delayed(const Duration(milliseconds: 300));
      await service.setVolume(0.4);
      await until(() => backend.volumesAtPause.isNotEmpty);
      expect(standby.lastVolumeLinear, 0.4);
      expect(backend.lastVolumeLinear, 0.0);
      expect(service.volume, 0.4);
    });

    test('倍速、无缝、均衡器也打到第二个后端上；2× 时斜坡按实际时间折半', () async {
      await service.setRate(2);
      await service.setGapless(false);
      await service.setEqualizer([1, 0, 0, 0, 0, 0, 0]);
      await startCrossfading(['a', 'b']);
      backend.tick(blendAt);
      await pumpEventQueue();
      expect(service.currentId, 'b');
      expect(standby.lastRate, 2);
      expect(standby.lastGapless, isFalse);
      expect(standby.lastEq, [1, 0, 0, 0, 0, 0, 0]);
      // 剩下的 800ms 曲子按 2× 只占 400ms 实际时间。
      await until(() => backend.volumesAtPause.isNotEmpty);
      expect(standby.lastVolumeLinear, 1.0);
      expect(backend.lastVolumeLinear, 0.0);
    });

    test('淡入淡出和交叉淡化一起开：新曲不叠第二层淡入', () async {
      await service.setFade(true);
      await startCrossfading(['a', 'b']);
      await Future<void>.delayed(const Duration(milliseconds: 700));
      backend.tick(blendAt);
      await pumpEventQueue();
      expect(service.currentId, 'b');
      expect(standby.volumesAtPlay, [0.0]);

      await until(() => backend.volumesAtPause.isNotEmpty);
      expect(standby.lastVolumeLinear, 1.0);
      // 叠完之后不会又从 0 淡入一次。
      standby.tick(5000);
      await Future<void>.delayed(const Duration(milliseconds: 300));
      expect(standby.lastVolumeLinear, 1.0);
    });

    test('淡入淡出开着、叠着的时候暂停：继续播放时新曲从静音重新淡入', () async {
      await service.setFade(true);
      await startCrossfading(['a', 'b']);
      await Future<void>.delayed(const Duration(milliseconds: 700));
      backend.tick(blendAt);
      await pumpEventQueue();
      await Future<void>.delayed(const Duration(milliseconds: 200));

      await service.toggle();
      await pumpEventQueue();
      expect(service.status, PlayerStatus.paused);
      expect(backend.volumesAtPause, hasLength(1)); // 旧曲停了，不再回来

      await service.toggle();
      await pumpEventQueue();
      expect(standby.volumesAtPlay.last, 0.0);
      await until(() => standby.lastVolumeLinear == 1.0);
      expect(backend.volumesAtPause, hasLength(1));
    });

    test('退出时两个后端都释放；没打开过交叉淡化就不建第二个', () async {
      await startCrossfading(['a', 'b']);
      backend.tick(preloadAt);
      await pumpEventQueue();
      await service.shutdown();
      expect(backend.disposeCount, 1);
      expect(standby.disposeCount, 1);
    });

    test('交叉淡化关着（缺省）：快完时什么也不预载', () async {
      await startPlaying(['a', 'b']);
      backend.tick(blendAt);
      await pumpEventQueue();
      expect(standby.opened, isEmpty);
      await service.shutdown();
      expect(standby.disposeCount, 0); // 第二个后端从没被建出来
    });

    test('给不出第二个后端（没给 createStandby）：当交叉淡化用不了，照常切歌', () async {
      final soloBackend = FakeAudioBackend();
      final solo = PlayerService(
        backend: soloBackend,
        recordPlay: (_) async {},
        savePosition: (_, __) async {},
        persistSession: (_) async {},
        resolvePath: (id) async => '/music/$id.mp3',
      );
      addTearDown(() async {
        await solo.shutdown();
        solo.dispose();
        await soloBackend.close();
      });

      await solo.setCrossfade(1);
      await solo.playQueue(['a', 'b']);
      await pumpEventQueue();
      soloBackend.tick(preloadAt);
      await pumpEventQueue();
      expect(soloBackend.opened, ['/music/a.mp3']); // 没处预载

      soloBackend.complete();
      await pumpEventQueue();
      expect(solo.currentId, 'b');
      expect(soloBackend.opened, ['/music/a.mp3', '/music/b.mp3']);
    });
  });

  group('切歌时立刻停止旧曲（防网页/云端异步解析期间旧曲继续播）', () {
    test('新曲解析耗时期间，旧曲在切歌瞬间立刻暂停而不是继续播放', () async {
      final gate = Completer<String?>();
      resolveOverride = (id) async {
        if (id == 'b') return gate.future;
        return '/music/$id.mp3';
      };

      await startPlaying(['a', 'b']);
      expect(service.currentId, 'a');
      expect(service.status, PlayerStatus.playing);
      expect(backend.volumesAtPause, isEmpty);

      // 点下一首：b 的地址还在异步解析（如网页拉取 Blob / 查缓存 / 续期）。
      final switching = service.next();
      await pumpEventQueue();

      expect(service.currentId, 'b');
      expect(service.status, PlayerStatus.loading);
      // 关键断言：b 还没解析出来之前，旧曲 a 必须已经立刻暂停。
      expect(backend.volumesAtPause, hasLength(1));
      expect(backend.opened, ['/music/a.mp3']);

      // b 解析完成后正常开播。
      gate.complete('/music/b.mp3');
      await switching;
      await pumpEventQueue();
      expect(backend.opened, ['/music/a.mp3', '/music/b.mp3']);
      expect(service.status, PlayerStatus.playing);
    });

    test('开启淡入淡出且新曲解析耗时：旧曲先淡出到静音再暂停，不持续出声', () async {
      final gate = Completer<String?>();
      resolveOverride = (id) async {
        if (id == 'b') return gate.future;
        return '/music/$id.mp3';
      };

      await service.setFade(true);
      await startPlaying(['a', 'b']);
      await Future<void>.delayed(const Duration(milliseconds: 250));

      final switching = service.next();
      await Future<void>.delayed(const Duration(milliseconds: 260));
      expect(service.currentId, 'b');
      expect(service.status, PlayerStatus.loading);
      expect(backend.volumesAtPause, [0.0]);

      gate.complete('/music/b.mp3');
      await switching;
      await pumpEventQueue();
      expect(backend.opened, ['/music/a.mp3', '/music/b.mp3']);
      expect(service.status, PlayerStatus.playing);
    });

    test('播放失败提示优先展示歌名而不是内部 UUID', () async {
      final titledBackend = FakeAudioBackend();
      final titled = PlayerService(
        backend: titledBackend,
        recordPlay: (_) async {},
        savePosition: (_, __) async {},
        persistSession: (_) async {},
        resolvePath: (id) async => id == 'uuid-1' ? null : '/music/$id.mp3',
        resolveTitle: (id) async => id == 'uuid-1' ? 'Fly Away' : id,
      );
      addTearDown(() async {
        await titled.shutdown();
        titled.dispose();
        await titledBackend.close();
      });

      final got = <String>[];
      final sub = titled.notices.listen(got.add);
      addTearDown(sub.cancel);

      await titled.playQueue(['uuid-1', 'uuid-2']);
      await pumpEventQueue();
      expect(got.single, contains('无法播放 Fly Away'));
      expect(got.single, isNot(contains('uuid-1')));
    });

    test('恢复远程 HTTP 会话：启动时不提前拉流建连接，点播放才用新鲜连接打开并跳回断点', () async {
      resolveOverride = (id) async => 'http://127.0.0.1:8765/tok/t/$id';
      await service.restoreSession('a', 145799,
          queueIds: ['a', 'b'], queueIndex: 0);
      await pumpEventQueue();

      expect(service.status, PlayerStatus.paused);
      expect(service.currentId, 'a');
      expect(service.positionMs, 145799);
      expect(backend.opened, isEmpty, reason: '启动恢复远程曲目不该在点播放前向代理拉流');
      expect(notices, isEmpty);

      // 暂停态拖动进度条仍能更新断点。
      await service.seek(60000);
      expect(service.positionMs, 60000);
      expect(backend.opened, isEmpty);

      // 点播放才打开新鲜连接并跳到断点。
      await service.toggle();
      await pumpEventQueue();
      expect(backend.opened, ['http://127.0.0.1:8765/tok/t/a']);
      expect(backend.seeks, [60000]);
      expect(service.status, PlayerStatus.playing);
      expect(service.currentId, 'a');
    });

    test('暂停态收到后端连接断开错误：不弹报错、不擅自跳下一首，点播放从原断点重开', () async {
      await startPlaying(['a', 'b']);
      backend.tick(52000);
      await pumpEventQueue();
      await service.toggle(); // 暂停
      await pumpEventQueue();
      expect(service.status, PlayerStatus.paused);

      // 模拟暂停期间旧远程流连接过期/断开，后端异步抛出错误。
      backend.fail('http stream closed');
      await pumpEventQueue();
      expect(notices, isEmpty);
      expect(service.currentId, 'a');
      expect(service.status, PlayerStatus.paused);

      // 用户再点播放：用新鲜连接重开当前曲并回到原断点。
      await service.toggle();
      await pumpEventQueue();
      expect(service.currentId, 'a');
      expect(service.status, PlayerStatus.playing);
      expect(backend.opened, ['/music/a.mp3', '/music/a.mp3']);
      expect(backend.seeks.last, 52000);
    });

    test('播放进入结尾前 30 秒内自动触发下一首预缓存；单曲循环不触发；改模式取消旧预取', () async {
      final prefetched = <String>[];
      var cancelCount = 0;
      final pfBackend = FakeAudioBackend();
      final pf = PlayerService(
        backend: pfBackend,
        recordPlay: (_) async {},
        savePosition: (_, __) async {},
        persistSession: (_) async {},
        resolvePath: (id) async => '/music/$id.mp3',
        prefetchNext: (id) async {
          prefetched.add(id);
        },
        cancelPrefetch: () => cancelCount++,
      );
      addTearDown(() async {
        await pf.shutdown();
        pf.dispose();
        await pfBackend.close();
      });

      await pf.playQueue(['a', 'b', 'c']);
      await pumpEventQueue();

      // 默认总长 200000ms：刚播 10 秒（剩余 190 秒）不应触发预缓存。
      pfBackend.tick(10000);
      await pumpEventQueue();
      expect(prefetched, isEmpty);

      // 播到剩余 25 秒（175000ms）：自动触发一次预缓存下一首 b。
      pfBackend.tick(175000);
      await pumpEventQueue();
      expect(prefetched, ['b']);

      // 同一首歌继续往前走不重复触发。
      pfBackend.tick(180000);
      await pumpEventQueue();
      expect(prefetched, ['b']);

      // 改成单曲循环：取消刚才对 b 的预取。
      pf.setMode(PlayMode.repeatOne);
      expect(cancelCount, 1);
      pfBackend.tick(185000);
      await pumpEventQueue();
      expect(prefetched, ['b']); // 单曲循环不再预取下一首

      // 切回顺序播放：重新触发预取 b，然后自然切到 b 不取消对 b 的预取。
      pf.setMode(PlayMode.sequential);
      pfBackend.tick(190000);
      await pumpEventQueue();
      expect(prefetched, ['b', 'b']);
      pfBackend.complete();
      await pumpEventQueue();
      expect(pf.currentId, 'b');
      expect(cancelCount, 1, reason: '自然进入刚刚预取的那一首时不取消');
    });

    test('已从曲库彻底移除的残留曲目：自动从队列摘除、持久化并静默跳下一首，不弹 UUID 报错', () async {
      final b = FakeAudioBackend();
      final persisted = <PlaybackSession>[];
      final got = <String>[];
      final s = PlayerService(
        backend: b,
        recordPlay: (_) async {},
        savePosition: (_, __) async {},
        persistSession: (session) async => persisted.add(session),
        resolvePath: (id) async =>
            id == 'deleted-uuid' ? null : '/music/$id.mp3',
        resolveTitle: (id) async => id == 'deleted-uuid' ? null : '歌名-$id',
      );
      addTearDown(() async {
        await s.shutdown();
        s.dispose();
        await b.close();
      });
      final sub = s.notices.listen(got.add);
      addTearDown(sub.cancel);

      await s.playQueue(['deleted-uuid', 'alive-1', 'alive-2']);
      await pumpEventQueue();

      expect(got, isEmpty, reason: '已彻底删掉的旧队列残留曲目应静默清理，不弹 UUID 报错');
      expect(s.currentId, 'alive-1');
      expect(s.queueIds, ['alive-1', 'alive-2']);
      expect(s.status, PlayerStatus.playing);
      expect(persisted.last.queueIds, ['alive-1', 'alive-2']);
    });

    test('pruneMissingTracks 批量剔除队列中已删曲目：保留当前曲不中断播放，并写回持久化', () async {
      final b = FakeAudioBackend();
      final persisted = <PlaybackSession>[];
      final s = PlayerService(
        backend: b,
        recordPlay: (_) async {},
        savePosition: (_, __) async {},
        persistSession: (session) async => persisted.add(session),
        resolvePath: (id) async => '/music/$id.mp3',
      );
      addTearDown(() async {
        await s.shutdown();
        s.dispose();
        await b.close();
      });

      await s.playQueue(['a', 'dead-1', 'b', 'dead-2', 'c'], startIndex: 2);
      await pumpEventQueue();
      expect(s.currentId, 'b');
      expect(s.status, PlayerStatus.playing);

      final removed = await s.pruneMissingTracks({'a', 'b', 'c'});
      expect(removed, 2);
      expect(s.currentId, 'b', reason: '当前曲仍在库里，不中断播放');
      expect(s.queueIds, ['a', 'b', 'c']);
      expect(s.status, PlayerStatus.playing);
      expect(persisted.last.queueIds, ['a', 'b', 'c']);
      expect(persisted.last.queueIndex, 1);

      // 连当前曲 b 也被删掉时，自动平滑切到下一首 c。
      final removed2 = await s.pruneMissingTracks({'a', 'c'});
      await pumpEventQueue();
      expect(removed2, 1);
      expect(s.currentId, 'c');
      expect(s.queueIds, ['a', 'c']);
      expect(s.status, PlayerStatus.playing);
    });

    test('连续失败 5 首后：纯本地跳到队列中下一首可离线播放的曲目，不再逐首打网络', () async {
      final b = FakeAudioBackend();
      final resolved = <String>[];
      final notices = <String>[];
      final s = PlayerService(
        backend: b,
        recordPlay: (_) async {},
        savePosition: (_, __) async {},
        persistSession: (_) async {},
        resolvePath: (id) async {
          resolved.add(id);
          if (id == 'offline-hit') return '/cache/offline-hit.m4a';
          return null;
        },
        isPlayableOffline: (id) async => id == 'offline-hit',
      );
      final sub = s.notices.listen(notices.add);
      addTearDown(() async {
        await sub.cancel();
        await s.shutdown();
        s.dispose();
        await b.close();
      });

      await s.playQueue([
        'f1',
        'f2',
        'f3',
        'f4',
        'f5',
        'net-1',
        'net-2',
        'net-3',
        'offline-hit',
      ]);
      await pumpEventQueue();

      expect(s.currentId, 'offline-hit');
      expect(s.status, PlayerStatus.playing);
      // net-1/net-2/net-3 未离线缓存，被纯本地跳过，没有再调用 resolvePath 打网络。
      expect(resolved, ['f1', 'f2', 'f3', 'f4', 'f5', 'offline-hit']);
      expect(
        notices.any((m) => m.contains('已自动跳到下一首可离线播放的曲目')),
        isTrue,
      );
    });

    test('连续失败 5 首且队列无离线可播曲目时：立刻停下并提示，不扫描整队网络', () async {
      final b = FakeAudioBackend();
      final resolved = <String>[];
      final notices = <String>[];
      final s = PlayerService(
        backend: b,
        recordPlay: (_) async {},
        savePosition: (_, __) async {},
        persistSession: (_) async {},
        resolvePath: (id) async {
          resolved.add(id);
          return null;
        },
        isPlayableOffline: (_) async => false,
      );
      final sub = s.notices.listen(notices.add);
      addTearDown(() async {
        await sub.cancel();
        await s.shutdown();
        s.dispose();
        await b.close();
      });

      await s.playQueue(['f1', 'f2', 'f3', 'f4', 'f5', 'f6', 'f7', 'f8']);
      await pumpEventQueue();

      expect(s.status, PlayerStatus.error);
      expect(resolved, ['f1', 'f2', 'f3', 'f4', 'f5']);
      expect(notices.any((m) => m.contains('当前列表暂无离线可播曲目')), isTrue);
    });

    test('在线搜歌队列切歌时：与音乐库一致，新歌解析期间旧曲立刻淡出并暂停', () async {
      final b = FakeAudioBackend();
      final s = PlayerService(
        backend: b,
        recordPlay: (_) async {},
        savePosition: (_, __) async {},
        persistSession: (_) async {},
        resolvePath: (id) async => '/music/$id.mp3',
      );
      addTearDown(() async {
        await s.shutdown();
        s.dispose();
        await b.close();
      });
      await s.setFade(true);

      final secondUrl = Completer<String>();
      await s.playStreamQueue([
        StreamQueueItem(
          id: 's1',
          meta: const StreamPreviewMeta(title: '第一首', durationMs: 180000),
          resolveUrl: () async => 'https://example.com/1.mp3',
        ),
        StreamQueueItem(
          id: 's2',
          meta: const StreamPreviewMeta(title: '第二首', durationMs: 180000),
          resolveUrl: () => secondUrl.future,
        ),
      ]);
      await pumpEventQueue();
      expect(s.status, PlayerStatus.playing);

      final nextFuture = s.next();
      // 给淡出 + pause 足够时间，此时第二首直链仍未返回。
      await Future<void>.delayed(const Duration(milliseconds: 260));
      await pumpEventQueue();
      expect(s.streamIndex, 1);
      expect(s.status, PlayerStatus.loading);
      expect(b.volumesAtPause, [0.0]);

      secondUrl.complete('https://example.com/2.mp3');
      await nextFuture;
      await pumpEventQueue();
      expect(s.streamIndex, 1);
      expect(s.status, PlayerStatus.playing);
    });

    test('省流副本播放失败时：自动绕过省流重试原始音质并提示', () async {
      final b = FakeAudioBackend();
      final notices = <String>[];
      var bypassed = false;
      final resolved = <String>[];
      final s = PlayerService(
        backend: b,
        recordPlay: (_) async {},
        savePosition: (_, __) async {},
        persistSession: (_) async {},
        resolvePath: (id) async {
          resolved.add('$id:${bypassed ? 'orig' : 'saver'}');
          return bypassed ? '/music/$id.flac' : '/cache/$id.m4a';
        },
        bypassVariantOnFailure: (id) {
          if (bypassed) return false;
          bypassed = true;
          return true;
        },
      );
      final sub = s.notices.listen(notices.add);
      addTearDown(() async {
        await sub.cancel();
        await s.shutdown();
        s.dispose();
        await b.close();
      });

      await s.playQueue(['t1', 't2']);
      await pumpEventQueue();
      expect(s.currentId, 't1');

      // 模拟省流 .m4a 解码失败。
      b.fail('decode error on m4a');
      await pumpEventQueue();

      expect(s.currentId, 't1', reason: '应留在当前曲目重试原始音质，而不是直接跳下一首');
      expect(s.status, PlayerStatus.playing);
      expect(resolved, ['t1:saver', 't1:orig']);
      expect(
        notices.any((m) => m.contains('省流副本播放失败，已自动切换为原始音质播放')),
        isTrue,
      );
    });
  });

  group('在线流队列失败与手动切换打断', () {
    test('整队直链解析失败时只报第一条提示并停在 error（不刷屏、不死循环）', () async {
      final items = [
        StreamQueueItem(
          id: 's1',
          meta: const StreamPreviewMeta(title: '坏歌1'),
          resolveUrl: () async => throw Exception('403'),
        ),
        StreamQueueItem(
          id: 's2',
          meta: const StreamPreviewMeta(title: '坏歌2'),
          resolveUrl: () async => throw Exception('403'),
        ),
        StreamQueueItem(
          id: 's3',
          meta: const StreamPreviewMeta(title: '坏歌3'),
          resolveUrl: () async => throw Exception('403'),
        ),
      ];

      await service.playStreamQueue(items, startIndex: 0);
      await pumpEventQueue();

      expect(service.status, PlayerStatus.error);
      expect(notices.length, 1);
      expect(notices.first, contains('坏歌1'));
    });

    test('失败解析过程中手动切到可播放歌曲会立刻打断旧流程且不报旧错误', () async {
      final slowFail = Completer<String>();
      final badQueue = [
        StreamQueueItem(
          id: 'bad1',
          meta: const StreamPreviewMeta(title: '卡住的坏歌1'),
          resolveUrl: () => slowFail.future,
        ),
        StreamQueueItem(
          id: 'bad2',
          meta: const StreamPreviewMeta(title: '卡住的坏歌2'),
          resolveUrl: () async => throw Exception('should never run'),
        ),
      ];
      final goodQueue = [
        StreamQueueItem(
          id: 'good1',
          meta: const StreamPreviewMeta(title: '好歌1', durationMs: 180000),
          resolveUrl: () async => 'https://example.com/good1.m4a',
        ),
      ];

      final badFuture = service.playStreamQueue(badQueue, startIndex: 0);
      await pumpEventQueue();

      await service.playStreamQueue(goodQueue, startIndex: 0);
      slowFail.completeError(Exception('late 403'));
      await badFuture;
      await pumpEventQueue();

      expect(service.status, PlayerStatus.playing);
      expect(service.streamMeta?.title, '好歌1');
      expect(notices, isEmpty);
      expect(backend.opened, ['https://example.com/good1.m4a']);
    });

    test('流队列打开时连续报错最多绕一圈并只发一条提示（repeatAll 下不死循环）', () async {
      service.setMode(PlayMode.repeatAll);
      backend.beforeOpen = (_) async {
        backend.errorOnOpen = 'http 403';
      };
      final items = [
        StreamQueueItem(
          id: 'e1',
          meta: const StreamPreviewMeta(title: '坏流1', durationMs: 180000),
          resolveUrl: () async => 'https://example.com/e1.mp3',
        ),
        StreamQueueItem(
          id: 'e2',
          meta: const StreamPreviewMeta(title: '坏流2', durationMs: 180000),
          resolveUrl: () async => 'https://example.com/e2.mp3',
        ),
      ];

      await service.playStreamQueue(items, startIndex: 0);
      await pumpEventQueue();

      expect(service.status, PlayerStatus.error);
      expect(notices.length, 1);
      expect(notices.first, contains('坏流1'));
      expect(backend.opened, [
        'https://example.com/e1.mp3',
        'https://example.com/e2.mp3',
      ]);
    });
  });
}
