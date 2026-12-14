// 桌面悬浮歌词的 Dart 一半（design.md §7.8）：哪一句在唱、第二行放什么、逐字
// 上色推到哪，以及对原生那几个回调的反应。宿主是记账的假件
// （test/fake_desktop_host.dart），播放器是假后端的 PlayerService。

import 'dart:io';

import 'package:fake_async/fake_async.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:yinxia/config/app_config.dart';
import 'package:yinxia/config/app_config_file.dart';
import 'package:yinxia/config/providers.dart';
import 'package:yinxia/core/models/lyrics.dart';
import 'package:yinxia/playback/floating_lyrics.dart';
import 'package:yinxia/playback/player_providers.dart';
import 'package:yinxia/platform/desktop_host.dart';

import '../core_test_util.dart' show deleteTempDir;
import '../fake_desktop_host.dart';
import '../fake_player.dart';

/// 一份带译文、带逐字时间、带间奏的歌词：
///   0     你好世界（逐字：你 0 / 好 600 / 世 1200 / 界 1800）  译文 hello world
///   3000  第二句                                              译文 line two
///   5000  （空行：间奏）
///   6000  最后一句（没有译文）
///   7000  尾句
const _doc = Lyrics(source: 'sidecar', synced: true, lines: [
  LyricLine(timeMs: 0, text: '你好世界', words: [
    LyricWord(timeMs: 0, text: '你'),
    LyricWord(timeMs: 600, text: '好'),
    LyricWord(timeMs: 1200, text: '世'),
    LyricWord(timeMs: 1800, text: '界'),
  ]),
  LyricLine(timeMs: 0, text: 'hello world', kind: LyricKind.translation),
  LyricLine(timeMs: 3000, text: '第二句'),
  LyricLine(timeMs: 3000, text: 'line two', kind: LyricKind.translation),
  LyricLine(timeMs: 5000, text: ''),
  LyricLine(timeMs: 6000, text: '最后一句'),
  LyricLine(timeMs: 7000, text: '尾句'),
]);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late FakeDesktopHost host;
  late FakePlayer player;
  late List<FloatingLyricsOptions> changed;
  late List<(int, int)> moved;
  var closed = 0;

  /// 把播放器放到「正在播 a，位置在 [positionMs]」，歌词是 [_doc]。
  Future<FloatingLyricsController> create(FakeAsync async,
      {int positionMs = 500}) async {
    host = FakeDesktopHost();
    player = FakePlayer(paths: (id) => '/music/$id.wav');
    changed = [];
    moved = [];
    closed = 0;
    final controller = FloatingLyricsController(
      host: host,
      player: player.service,
      onOptionsChanged: changed.add,
      onClosed: () => closed++,
      onMoved: (x, y) => moved.add((x, y)),
      monotonicMs: () => async.elapsed.inMilliseconds,
    );
    await player.service.playQueue(['a']);
    async.flushMicrotasks();
    player.backend.tick(positionMs);
    async.flushMicrotasks();
    async.flushMicrotasks();
    controller.setLyrics(_doc);
    return controller;
  }

  group('控制器', () {
    test('打开：显示窗口，推当前这一句（原文 + 译文）和上色位置', () {
      fakeAsync((async) {
        create(async).then((controller) async {
          expect(await controller.setEnabled(true, x: -1, y: -1), isTrue);
          expect(controller.enabled.value, isTrue);

          final shown = host.lastArgs('floatingLyricsShow')!;
          expect(shown['x'], -1);
          expect(shown['locked'], isFalse);
          expect(shown['dualLine'], isTrue);
          expect(shown['fontSize'], 44.0);
          // 菜单文字随显示调用一起发过去（原生那边不留字符串）。
          expect(shown['lockLabel'], '锁定歌词');
          expect(shown['closeLabel'], '关闭桌面歌词');

          // 500ms：第一个字唱了 500/600。
          expect(host.floatingLines, [('你好世界', 'hello world')]);
          expect(host.floatingProgress.last, closeTo(500 / 600, 1e-6));
          controller.dispose();
        });
        async.flushMicrotasks();
      });
    });

    test('逐字上色在两次位置更新之间按时间往前推；换行就换内容', () {
      fakeAsync((async) {
        create(async).then((controller) async {
          await controller.setEnabled(true);
          // 40ms 一格：400ms 之后大约在 900ms（「好」唱了一半）。
          async.elapse(const Duration(milliseconds: 400));
          expect(host.floatingProgress.last, closeTo(900 / 600, 0.08));

          // 播放器报了新位置：以它为准（跳到间奏之后的那句）。
          player.backend.tick(6200);
          async.flushMicrotasks();
          expect(host.floatingLines.last, ('最后一句', '尾句'));

          // 「最后一句」没有逐字时间：只推一次 -1。
          final before = host.floatingProgress.length;
          async.elapse(const Duration(milliseconds: 800));
          expect(host.floatingProgress.last, -1);
          expect(host.floatingProgress.length, before);

          controller.dispose();
        });
        async.flushMicrotasks();
      });
    });

    test('第二行：有译文放译文，没有就放下一句；关掉双行什么都不放；间奏不显示', () {
      fakeAsync((async) {
        create(async).then((controller) async {
          await controller.setEnabled(true);
          expect(host.floatingLines.last, ('你好世界', 'hello world'));

          controller.options = const FloatingLyricsOptions(dualLine: false);
          async.flushMicrotasks();
          expect(host.lastArgs('floatingLyricsOptions')!['dualLine'], isFalse);
          expect(host.floatingLines.last, ('你好世界', ''));

          player.backend.tick(3100);
          async.flushMicrotasks();
          expect(host.floatingLines.last, ('第二句', ''));

          // 间奏：空行，什么都不显示。
          player.backend.tick(5200);
          async.flushMicrotasks();
          expect(host.floatingLines.last, ('', ''));

          // 内容没变就不重发。
          final count = host.count('floatingLyricsLine');
          player.backend.tick(5500);
          async.flushMicrotasks();
          expect(host.count('floatingLyricsLine'), count);

          controller.dispose();
        });
        async.flushMicrotasks();
      });
    });

    test('暂停时不起定时器，上色位置停在原地；关掉就收起窗口', () {
      fakeAsync((async) {
        create(async).then((controller) async {
          await controller.setEnabled(true);
          player.backend.setPlaying(false);
          async.flushMicrotasks();
          final count = host.floatingProgress.length;
          async.elapse(const Duration(seconds: 1));
          expect(host.floatingProgress.length, count);

          expect(await controller.setEnabled(false), isTrue);
          expect(controller.enabled.value, isFalse);
          expect(host.count('floatingLyricsHide'), 1);
          async.elapse(const Duration(seconds: 1));
          expect(host.count('floatingLyricsLine'), lessThanOrEqualTo(4));

          controller.dispose();
        });
        async.flushMicrotasks();
      });
    });

    test('没有曲目、歌词不同步、还没到第一句：推空行', () {
      fakeAsync((async) {
        create(async, positionMs: 0).then((controller) async {
          // 歌词换成没有时间轴的。
          controller
              .setLyrics(const Lyrics(source: null, synced: false, lines: []));
          async.flushMicrotasks();
          await controller.setEnabled(true);
          expect(host.floatingLines, [('', '')]);

          controller.setLyrics(_doc);
          async.flushMicrotasks();
          expect(host.floatingLines.last, ('你好世界', 'hello world'));

          // 队列空了。
          await player.service.playQueue([]);
          async.flushMicrotasks();
          expect(host.floatingLines.last, ('', ''));
          controller.dispose();
        });
        async.flushMicrotasks();
      });
    });

    test('原生那边的回调：关闭、改选项、拖动', () {
      fakeAsync((async) {
        create(async).then((controller) async {
          await controller.setEnabled(true);

          // 用户把窗口拖到别处：位置交给壳去存。
          host.moveFloatingLyrics(120, 340);
          async.flushMicrotasks();
          expect(moved, [(120, 340)]);

          // 双击锁定：选项变了。
          host.changeFloatingLyricsOptions(
              const FloatingLyricsOptions(locked: true));
          async.flushMicrotasks();
          expect(changed.single.locked, isTrue);
          expect(controller.options.locked, isTrue);
          // 没有重推回原生（那边本来就是这个状态）。
          expect(host.count('floatingLyricsOptions'), 0);

          // 在菜单里切了单行：内容要跟着变。
          host.changeFloatingLyricsOptions(
              const FloatingLyricsOptions(locked: true, dualLine: false));
          async.flushMicrotasks();
          expect(host.floatingLines.last, ('你好世界', ''));

          // 在菜单里点了关闭。
          host.closeFloatingLyrics();
          async.flushMicrotasks();
          expect(closed, 1);
          expect(controller.enabled.value, isFalse);

          controller.dispose();
        });
        async.flushMicrotasks();
      });
    });

    test('原生端不支持：打不开，也没有别的调用', () {
      fakeAsync((async) {
        create(async).then((controller) async {
          host.floatingResult = false;
          expect(await controller.setEnabled(true), isFalse);
          expect(controller.enabled.value, isFalse);
          expect(host.count('floatingLyricsLine'), 0);
          controller.dispose();
        });
        async.flushMicrotasks();
      });
    });
  });

  group('和原生的协议', () {
    const channel = MethodChannel('yinxia/desktop');

    test('显示调用带着选项和菜单文字；反向的三个事件解得出来', () async {
      final calls = <MethodCall>[];
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(channel, (call) async {
        calls.add(call);
        return true;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));

      final host = DesktopHost();
      final optionsChanged = <FloatingLyricsOptions>[];
      var closed = 0;
      final moved = <({int x, int y})>[];
      final subscriptions = [
        host.floatingLyricsOptions.listen(optionsChanged.add),
        host.floatingLyricsClosed.listen((_) => closed++),
        host.floatingLyricsMoved.listen(moved.add),
      ];
      addTearDown(() => [for (final s in subscriptions) s.cancel()]);

      expect(
          await host.showFloatingLyrics(
              x: 10, y: 20, options: const FloatingLyricsOptions(locked: true)),
          isTrue);
      final args = calls.single.arguments as Map;
      expect(args['x'], 10);
      expect(args['y'], 20);
      expect(args['locked'], isTrue);
      expect(args['dualLine'], isTrue);
      expect(args['fontSize'], 44.0);
      expect(
          args['smallLabel'], DesktopHost.floatingLyricsLabels['smallLabel']);

      await host.setFloatingLyricsLine(text: '一', sub: '二');
      await host.setFloatingLyricsProgress(1.5);
      await host
          .setFloatingLyricsOptions(const FloatingLyricsOptions(fontSize: 56));
      await host.hideFloatingLyrics();
      expect(calls.map((c) => c.method), [
        'floatingLyricsShow',
        'floatingLyricsLine',
        'floatingLyricsProgress',
        'floatingLyricsOptions',
        'floatingLyricsHide',
      ]);
      expect(calls[1].arguments, {'text': '一', 'sub': '二'});
      expect(calls[2].arguments, {'played': 1.5});
      expect(calls[3].arguments['fontSize'], 56.0);

      Future<void> push(String method, Object? args) async {
        messenger.handlePlatformMessage(
          channel.name,
          const StandardMethodCodec()
              .encodeMethodCall(MethodCall(method, args)),
          (_) {},
        );
        await Future<void>.delayed(Duration.zero);
      }

      await push('floatingLyricsOptions', {'locked': true, 'fontSize': 56});
      await push('floatingLyricsMoved', {'x': 3, 'y': 4});
      await push('floatingLyricsClosed', null);
      expect(optionsChanged.single,
          const FloatingLyricsOptions(locked: true, fontSize: 56));
      expect(moved.single, (x: 3, y: 4));
      expect(closed, 1);
    });
  });

  test('配置：缺省关、双行、中号字、没拖过；写进去读得回来', () async {
    final dir = Directory.systemTemp.createTempSync('yx_floating_');
    addTearDown(() => deleteTempDir(dir));
    final config = await loadAppConfig(dir.path);
    expect(config.lyricsFloating, isFalse);
    expect(config.lyricsFloatingLocked, isFalse);
    expect(config.lyricsFloatingDualLine, isTrue);
    expect(config.lyricsFloatingFontSize, 44);
    expect(config.lyricsFloatingX, -1);
    expect(config.lyricsFloatingY, -1);

    config
      ..lyricsFloating = true
      ..lyricsFloatingLocked = true
      ..lyricsFloatingDualLine = false
      ..lyricsFloatingFontSize = 32
      ..lyricsFloatingX = 88
      ..lyricsFloatingY = 440;
    await config.save();
    final reloaded = await loadAppConfig(dir.path);
    expect(reloaded.lyricsFloating, isTrue);
    expect(reloaded.lyricsFloatingLocked, isTrue);
    expect(reloaded.lyricsFloatingDualLine, isFalse);
    expect(reloaded.lyricsFloatingFontSize, 32);
    expect(reloaded.lyricsFloatingX, 88);
    expect(reloaded.lyricsFloatingY, 440);
  });

  group('装配（Provider）', () {
    test('config 里开着：控制器一建出来就显示窗口，选项取自 config', () async {
      final host = FakeDesktopHost();
      final player = FakePlayer();
      final config = AppConfig.forTesting()
        ..lyricsFloating = true
        ..lyricsFloatingLocked = true
        ..lyricsFloatingFontSize = 56
        ..lyricsFloatingX = 70
        ..lyricsFloatingY = 700;
      final container = ProviderContainer(overrides: [
        desktopHostProvider.overrideWithValue(host),
        playerServiceProvider.overrideWith((ref) => player.service),
        appConfigProvider.overrideWithValue(config),
      ]);
      addTearDown(container.dispose);
      addTearDown(host.close);

      final controller = container.read(floatingLyricsControllerProvider);
      await Future<void>.delayed(Duration.zero);
      expect(controller.enabled.value, isTrue);
      final shown = host.lastArgs('floatingLyricsShow')!;
      expect(shown['x'], 70);
      expect(shown['y'], 700);
      expect(shown['locked'], isTrue);
      expect(shown['fontSize'], 56.0);

      // 用户在那个窗口上改了选项：写回 config。
      host.changeFloatingLyricsOptions(
          const FloatingLyricsOptions(locked: false, fontSize: 32));
      await Future<void>.delayed(Duration.zero);
      expect(config.lyricsFloatingLocked, isFalse);
      expect(config.lyricsFloatingFontSize, 32);

      // 在它的菜单里关掉：config 里的开关跟着关。
      host.closeFloatingLyrics();
      await Future<void>.delayed(Duration.zero);
      expect(config.lyricsFloating, isFalse);
      expect(controller.enabled.value, isFalse);
    });

    test('config 里关着：什么都不发', () async {
      final host = FakeDesktopHost();
      final player = FakePlayer();
      final container = ProviderContainer(overrides: [
        desktopHostProvider.overrideWithValue(host),
        playerServiceProvider.overrideWith((ref) => player.service),
        appConfigProvider.overrideWithValue(AppConfig.forTesting()),
      ]);
      addTearDown(container.dispose);
      addTearDown(host.close);

      expect(container.read(floatingLyricsControllerProvider).enabled.value,
          isFalse);
      expect(host.calls, isEmpty);
    });
  });

  group('当前歌词', () {
    test('没有在播的曲目时是 null（不去读库）', () async {
      final player = FakePlayer();
      final container = ProviderContainer(overrides: [
        playerServiceProvider.overrideWith((ref) => player.service),
        appConfigProvider.overrideWithValue(AppConfig.forTesting()),
      ]);
      addTearDown(container.dispose);
      // 没有曲目：null，而且不会去碰 lyricsProvider（那要读库）。
      await Future<void>.delayed(Duration.zero);
      expect(container.read(currentLyricsProvider), isNull);
    });
  });
}
