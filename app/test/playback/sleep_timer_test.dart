import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:yinxia/config/app_config.dart';
import 'package:yinxia/config/app_config_store.dart';
import 'package:yinxia/config/providers.dart';
import 'package:yinxia/playback/playback_queue.dart';
import 'package:yinxia/playback/player_providers.dart';
import 'package:yinxia/playback/player_service.dart';
import 'package:yinxia/ui/playback/sleep_timer_sheet.dart';

import 'fake_audio_backend.dart';

void main() {
  PlayerService makeService(FakeAudioBackend backend) => PlayerService(
        backend: backend,
        recordPlay: (_) async {},
        savePosition: (_, __) async {},
        persistSession: (_) async {},
        resolvePath: (id) async => '/music/$id.mp3',
      );

  group('SleepTimerController', () {
    test('定时关闭倒计时进入最后 10 秒平滑淡出，归零暂停并恢复音量倍率', () async {
      final backend = FakeAudioBackend();
      final service = makeService(backend);
      final timer = SleepTimerController(
        service,
        tickInterval: const Duration(milliseconds: 2),
      );
      final notices = <String>[];
      final sub = timer.notices.listen(notices.add);
      addTearDown(() async {
        await sub.cancel();
        timer.dispose();
        await service.shutdown();
        service.dispose();
        await backend.close();
      });

      await service.setVolume(0.8);
      await service.playQueue(['a', 'b']);
      await pumpEventQueue();
      expect(service.status, PlayerStatus.playing);

      timer.start(1); // 60 秒 -> 60 个 2ms tick ≈ 120ms
      expect(timer.isActive, isTrue);
      expect(timer.shortLabel, '01:00');

      await Future<void>.delayed(const Duration(milliseconds: 280));
      await pumpEventQueue();

      expect(timer.isActive, isFalse);
      expect(service.status, PlayerStatus.paused);
      expect(notices.any((m) => m.contains('定时关闭时间已到')), isTrue);
      // 暂停后音量恢复为原来的 0.8，下次播放不静音。
      expect(backend.lastVolumeLinear, closeTo(0.8, 0.01));
    });

    test('播完整首歌再停止播放：到点不硬切，本首自然播完后停止（单曲循环也不重播）', () async {
      final backend = FakeAudioBackend();
      final service = makeService(backend);
      final timer = SleepTimerController(
        service,
        finishCurrentTrack: true,
        tickInterval: const Duration(milliseconds: 2),
      );
      final notices = <String>[];
      final sub = timer.notices.listen(notices.add);
      addTearDown(() async {
        await sub.cancel();
        timer.dispose();
        await service.shutdown();
        service.dispose();
        await backend.close();
      });

      service.setMode(PlayMode.repeatOne);
      await service.playQueue(['a', 'b']);
      await pumpEventQueue();

      timer.start(1);
      await Future<void>.delayed(const Duration(milliseconds: 260));
      await pumpEventQueue();

      // 到点了但还在播当前首，等待播完。
      expect(timer.isWaitingForTrackEnd, isTrue);
      expect(timer.shortLabel, '播完停');
      expect(service.status, PlayerStatus.playing);
      expect(service.currentId, 'a');

      // 当前首自然播完 → 直接停下，既不切到 b，也不重播 a。
      backend.complete();
      await pumpEventQueue();
      expect(service.status, PlayerStatus.idle);
      expect(service.currentId, 'a');
      expect(timer.isActive, isFalse);
      expect(notices.any((m) => m.contains('本首已播完')), isTrue);
    });

    test('智能防打断：剩余 ≤ 5 分钟时切歌自动顺延 10 分钟，冷却期内不重复叠加', () async {
      final backend = FakeAudioBackend();
      final service = makeService(backend);
      final timer = SleepTimerController(
        service,
        smartExtend: true,
        tickInterval: const Duration(seconds: 60),
      );
      final notices = <String>[];
      final sub = timer.notices.listen(notices.add);
      addTearDown(() async {
        await sub.cancel();
        timer.dispose();
        await service.shutdown();
        service.dispose();
        await backend.close();
      });

      await service.playQueue(['a', 'b', 'c']);
      await pumpEventQueue();

      timer.start(3); // 剩余 180 秒 ≤ 300 秒窗口
      expect(timer.remainingSeconds, 180);

      // 主动切歌 → 自动顺延 10 分钟（+600 秒）
      await service.next();
      await pumpEventQueue();
      expect(timer.remainingSeconds, 780);
      expect(notices.single, contains('顺延 10 分钟'));

      // 立刻再次切歌（冷却期内且剩余 > 5 分钟）→ 不再叠加
      await service.next();
      await pumpEventQueue();
      expect(timer.remainingSeconds, 780);
      expect(notices, hasLength(1));
    });

    test('无手动操作自动暂停：播放期间满设定时长自动暂停，手动切歌或调音量会重置计时', () async {
      final backend = FakeAudioBackend();
      final service = makeService(backend);
      final timer = SleepTimerController(
        service,
        idlePauseMinutes: 1, // 60 秒（60 个 2ms tick ≈ 120ms）
        tickInterval: const Duration(milliseconds: 2),
      );
      final notices = <String>[];
      final sub = timer.notices.listen(notices.add);
      addTearDown(() async {
        await sub.cancel();
        timer.dispose();
        await service.shutdown();
        service.dispose();
        await backend.close();
      });

      await service.playQueue(['a', 'b', 'c']);
      await pumpEventQueue();

      // 先跑约一半时间，然后手动调一下音量 → 计数应清零，不会马上暂停。
      await Future<void>.delayed(const Duration(milliseconds: 60));
      final beforeReset = timer.idlePlayingSeconds;
      expect(beforeReset, greaterThan(5));
      await service.setVolume(0.5);
      expect(timer.idlePlayingSeconds, lessThan(beforeReset));
      expect(service.status, PlayerStatus.playing);

      // 之后不再做任何手动操作 → 满 1 分钟（60 ticks）自动暂停并提示。
      await Future<void>.delayed(const Duration(milliseconds: 260));
      await pumpEventQueue();
      expect(service.status, PlayerStatus.paused);
      expect(notices.any((m) => m.contains('未操作，已自动暂停')), isTrue);
    });

    test('自动切下一首经过 loading 态时不重置无操作自动暂停计时', () async {
      final backend = FakeAudioBackend();
      final service = makeService(backend);
      final timer = SleepTimerController(
        service,
        idlePauseMinutes: 1,
        tickInterval: const Duration(milliseconds: 2),
      );
      addTearDown(() async {
        timer.dispose();
        await service.shutdown();
      });

      await service.playQueue(['t1', 't2']);
      await pumpEventQueue();
      expect(service.status, PlayerStatus.playing);

      await Future<void>.delayed(const Duration(milliseconds: 50));
      final beforeAutoNext = timer.idlePlayingSeconds;
      expect(beforeAutoNext, greaterThan(5));

      // 模拟自然播完自动切到下一首（期间会经过 PlayerStatus.loading）。
      backend.complete();
      await pumpEventQueue();
      expect(service.status, PlayerStatus.playing);
      expect(timer.idlePlayingSeconds, greaterThanOrEqualTo(beforeAutoNext));
    });
  });

  group('AppConfig 默认值与定时关闭面板', () {
    test('桌面默认 120 分钟无操作自动暂停，修改与偏好持久化正确', () async {
      final dir = await Directory.systemTemp.createTemp('yx-sleep-cfg-');
      addTearDown(() => dir.delete(recursive: true));

      final cfg = await loadAppConfig(dir.path);
      // 当前测试跑在桌面 VM（非 Android / iOS）上，默认 120 分钟（2 小时）。
      expect(cfg.playbackIdlePauseMinutes, 120);
      expect(cfg.sleepTimerSmart, isFalse);
      expect(cfg.sleepTimerFinishTrack, isFalse);

      cfg.playbackIdlePauseMinutes = 0;
      cfg.sleepTimerSmart = true;
      cfg.sleepTimerFinishTrack = true;
      await cfg.save();

      final reloaded = await loadAppConfig(dir.path);
      expect(reloaded.playbackIdlePauseMinutes, 0);
      expect(reloaded.sleepTimerSmart, isTrue);
      expect(reloaded.sleepTimerFinishTrack, isTrue);
    });

    testWidgets('定时关闭面板可点选预设、切换智能防打断与播完整首再停', (tester) async {
      tester.view.physicalSize = const Size(1280, 800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);

      final backend = FakeAudioBackend();
      final service = makeService(backend);
      final config = AppConfig.forTesting();
      final timer = SleepTimerController(
        service,
        idlePauseMinutes: 120,
        tickInterval: const Duration(hours: 1),
      );
      // ProviderScope 卸载时会自动 dispose ChangeNotifierProvider（service 与 timer），
      // 这里只确保定时关闭不再持有 pending timer。
      addTearDown(() {
        timer.cancel();
        timer.setIdlePauseMinutes(0);
      });

      await tester.pumpWidget(ProviderScope(
        overrides: [
          appConfigProvider.overrideWithValue(config),
          playerServiceProvider.overrideWith((ref) => service),
          sleepTimerProvider.overrideWith((ref) => timer),
        ],
        child: MaterialApp(
          home: Scaffold(
            body: Center(
              child: Builder(
                builder: (context) => ElevatedButton(
                  onPressed: () => showSleepTimerSheet(context),
                  child: const Text('打开定时'),
                ),
              ),
            ),
          ),
        ),
      ));

      await tester.tap(find.text('打开定时'));
      await tester.pumpAndSettle();

      expect(find.text('定时关闭'), findsOneWidget);
      expect(find.text('选择时间'), findsOneWidget);
      expect(find.text('智能防打断'), findsOneWidget);
      expect(find.text('无操作自动暂停'), findsOneWidget);
      expect(find.text('播完整首歌再停止播放'), findsOneWidget);

      await tester.tap(find.text('30'));
      await tester.pump();
      expect(timer.isActive, isTrue);
      expect(timer.selectedMinutes, 30);

      await tester.tap(find.text('播完整首歌再停止播放'));
      await tester.pump();
      expect(timer.finishCurrentTrack, isTrue);

      timer.cancel();
      await tester.pump();
    });
  });
}
