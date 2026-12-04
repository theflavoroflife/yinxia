// §6.3 PlayerService 的状态机用例：全走假后端（audio_backend.dart 的
// 立场注），纯 async，不需要真 DLL。每个用例验证的都是「事件进来 →
// 状态/副作用出去」的反应链，这正是设计里点名要测的部分（§10.2 M3）。
//
// 注意 pumpEventQueue：流事件是异步投递的，驱动一个事件后要泵完微任务
// 队列再断言（testWidgets 里对应 §15.7 陷阱 3 的 runAsync 套路，纯
// async 用例里 pumpEventQueue 就够）。
import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:yinxia/playback/playback_queue.dart';
import 'package:yinxia/playback/player_service.dart';

import 'fake_audio_backend.dart';

void main() {
  late FakeAudioBackend backend;
  late PlayerService service;

  /// 三个持久化桩的记录（recordPlay 只关心 id；另外两个是 (id, ms)）。
  late List<String> recordPlays;
  late List<(String, int)> saved;
  late List<(String, int)> sessions;
  late List<PlaybackSession> sessionSnapshots;
  late List<String> notices;

  /// 解析不到的 id（模拟「曲目刚被移出库」）。
  final missing = <String>{};
  Future<String?> Function(String id)? resolveOverride;
  Future<void> Function(String id, int ms)? beforeSave;

  setUp(() {
    backend = FakeAudioBackend();
    recordPlays = [];
    saved = [];
    sessions = [];
    sessionSnapshots = [];
    notices = [];
    missing.clear();
    resolveOverride = null;
    beforeSave = null;
    service = PlayerService(
      backend: backend,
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
    );
    service.notices.listen(notices.add);
  });

  tearDown(() async {
    await service.shutdown();
    service.dispose();
    await backend.close();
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
}
