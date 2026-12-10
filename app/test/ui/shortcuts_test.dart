// §7.5 桌面快捷键补全的 widget 用例：←/→ 快进快退、↑/↓ 音量、Ctrl+F
// 聚焦搜索、Esc 清搜索。对真 DLL（AppShell 默认 Tab 要建 SongsPage，
// 绕不开核心——同 app_shell_mobile_test 的立场）。Ctrl+O/Ctrl+Q 不在
// 这里：O 会开系统目录选择器（平台通道），Q 是 exit(0)——都不能在
// testWidgets 里真按。FakeAsync 收尾坑同 songs_page_test 文件头注。
import 'package:flutter/gestures.dart' show PointerDeviceKind;
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'package:yinxia/features/library/data/library_repository.dart';
import 'package:yinxia/features/library/providers.dart';
import 'package:yinxia/playback/player_service.dart';
import 'package:yinxia/ui/app_shell.dart';
import 'package:yinxia/ui/common/track_selection.dart';
import 'package:yinxia/ui/common/track_table.dart';
import 'package:yinxia/ui/library/songs_page.dart';

import '../core_test_util.dart';
import '../fake_player.dart';

void main() {
  group('AppShell 快捷键（§7.5）',
      skip: coreLibraryAvailable ? null : kNoCoreLibraryReason, () {
    Finder searchField() => find.widgetWithText(TextField, '搜索标题 / 艺术家 / 专辑');

    /// 加一个根目录（空目录即可）：SongsPage 没根目录时走 §7.4 的空状态，
    /// 搜索框根本不 build。挂上等值。
    Future<CoreFixture> fixtureWithRoot(WidgetTester tester) async {
      final f = await CoreFixture.open(registerTeardown: false);
      await LibraryRepository(f.core).addRoot(f.sub('music'));
      return f;
    }

    Future<void> pumpShell(
        WidgetTester tester, CoreFixture f, List<Override> overrides) async {
      // 不设 physicalSize：默认 800×600，窄屏分支（快捷键宽窄都生效，
      // _withShortcuts 包的是同一份 body）。
      await tester.pumpWidget(ProviderScope(
        overrides: [
          coreClientProvider.overrideWithValue(f.core),
          ...overrides,
        ],
        child: const MaterialApp(home: AppShell()),
      ));
      await tester.pumpAndSettle(
        const Duration(milliseconds: 200),
        EnginePhase.sendSemanticsUpdate,
        const Duration(seconds: 1),
      );
    }

    /// 键盘事件不走 tap 的 hit-test，直接给焦点树。焦点在壳的
    /// autofocus 节点上（刚 pump 完没人点过任何东西）。
    Future<void> key(WidgetTester tester, LogicalKeyboardKey k,
        {bool control = false}) async {
      if (control) {
        await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      }
      await tester.sendKeyEvent(k);
      if (control) await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.pump();
    }

    testWidgets('←/→：±5 秒（没在播不动）', (tester) async {
      final f = await CoreFixture.open(registerTeardown: false);
      final player =
          FakePlayer(paths: (id) => id == '01' ? r'C:\x\01.wav' : null);
      await pumpShell(tester, f, player.overrides);

      // 没在播：duration 未知，方向键是空操作。
      await key(tester, LogicalKeyboardKey.arrowRight);
      expect(player.service.positionMs, 0);
      expect(player.backend.seeks, isEmpty);

      // 放一首（假后端默认 200s）。
      await player.service.playQueue(['01']);
      await tester.pump();
      expect(player.service.durationMs, 200000);

      await key(tester, LogicalKeyboardKey.arrowRight);
      expect(player.backend.seeks, [5000]);
      expect(player.service.positionMs, 5000);
      await key(tester, LogicalKeyboardKey.arrowLeft);
      expect(player.backend.seeks, [5000, 0]);
      expect(player.service.positionMs, 0);

      await f.finishInBody();
    });

    testWidgets('↑/↓：音量 ±5%，钳在 0..1', (tester) async {
      final f = await CoreFixture.open(registerTeardown: false);
      final player = FakePlayer();
      await pumpShell(tester, f, player.overrides);

      // FakePlayer 直接造 service，初始音量 1.0。
      await key(tester, LogicalKeyboardKey.arrowDown);
      expect(player.service.volume, closeTo(0.95, 1e-9));
      await key(tester, LogicalKeyboardKey.arrowDown);
      expect(player.service.volume, closeTo(0.90, 1e-9));
      await key(tester, LogicalKeyboardKey.arrowUp);
      expect(player.service.volume, closeTo(0.95, 1e-9));
      // 顶到 1 再按也不越界（钳制在 service.setVolume 里）。
      await key(tester, LogicalKeyboardKey.arrowUp);
      await key(tester, LogicalKeyboardKey.arrowUp);
      await key(tester, LogicalKeyboardKey.arrowUp);
      expect(player.service.volume, 1.0);

      // 带着 Ctrl 也是音量（列表选中了行时 ↑ / ↓ 归列表，Ctrl + ↑ / ↓ 留给壳）。
      await key(tester, LogicalKeyboardKey.arrowDown, control: true);
      expect(player.service.volume, closeTo(0.95, 1e-9));
      await key(tester, LogicalKeyboardKey.arrowUp, control: true);
      expect(player.service.volume, 1.0);

      await f.finishInBody();
    });

    testWidgets('选中着曲目行时 ↑ / ↓ 挪光标（不动音量），Ctrl + ↑ / ↓ 才是音量；取消选中后 ↑ / ↓ 又是音量',
        (tester) async {
      // 三首真文件：行要真的在歌曲页里（§7.2 落地注「键盘和多选」）。
      final f = await CoreFixture.open(registerTeardown: false);
      for (var i = 1; i <= 3; i++) {
        writeWav(f.sub('music/${i.toString().padLeft(2, '0')}.wav'));
      }
      await LibraryRepository(f.core).addRoot(f.sub('music'));
      await LibraryRepository(f.core).startScan();
      await pumpUntilScanFinishes(tester, f.core);
      final player = FakePlayer();
      await pumpShell(tester, f, player.overrides);
      final container =
          ProviderScope.containerOf(tester.element(find.byType(AppShell)));
      final row = find.byType(TrackRow).first;

      // 没点过任何行：↑ / ↓ 是音量。
      await key(tester, LogicalKeyboardKey.arrowDown);
      expect(player.service.volume, closeTo(0.95, 1e-9));

      // 鼠标点一行：选中的行归表管，↑ / ↓ 挪光标，音量不动。
      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      await mouse.down(tester.getRect(row).center);
      await mouse.up();
      await tester.pump(const Duration(milliseconds: 400));
      final first = tester.widget<TrackRow>(row).track.id;
      expect(container.read(trackSelectionProvider).cursor, first);
      await key(tester, LogicalKeyboardKey.arrowDown);
      final moved = container.read(trackSelectionProvider).cursor;
      expect(moved, isNot(first));
      expect(player.service.volume, closeTo(0.95, 1e-9));

      // 带 Ctrl 的 ↑ / ↓ 表不管，照旧冒给壳当音量。
      await key(tester, LogicalKeyboardKey.arrowDown, control: true);
      expect(player.service.volume, closeTo(0.90, 1e-9));
      expect(container.read(trackSelectionProvider).cursor, moved);
      await key(tester, LogicalKeyboardKey.arrowUp, control: true);
      expect(player.service.volume, closeTo(0.95, 1e-9));

      // Esc 取消选中：↑ / ↓ 又是音量。
      await key(tester, LogicalKeyboardKey.escape);
      expect(container.read(trackSelectionProvider).isEmpty, isTrue);
      await key(tester, LogicalKeyboardKey.arrowDown);
      expect(player.service.volume, closeTo(0.90, 1e-9));

      await f.finishInBody();
    });

    testWidgets('Ctrl+F：聚焦当前分区的搜索框', (tester) async {
      final f = await fixtureWithRoot(tester);
      await pumpShell(tester, f, fakePlayerOverrides());

      await key(tester, LogicalKeyboardKey.keyF, control: true);
      await tester.pump();
      final field = tester.widget<TextField>(searchField());
      expect(field.focusNode?.hasFocus, isTrue);

      await f.finishInBody();
    });

    testWidgets('Ctrl+F：当前分区没有搜索框，切到歌曲页再聚焦', (tester) async {
      final f = await fixtureWithRoot(tester);
      await pumpShell(tester, f, fakePlayerOverrides());

      // 切到「我的」Tab（没有搜索框）。
      await tester.tap(find.text('我的'));
      await tester.pumpAndSettle(
        const Duration(milliseconds: 200),
        EnginePhase.sendSemanticsUpdate,
        const Duration(seconds: 1),
      );
      expect(find.byType(SongsPage), findsNothing);

      await key(tester, LogicalKeyboardKey.keyF, control: true);
      await tester.pump();
      await tester.pump();
      // 回到音乐库 Tab 的歌曲子分区，且搜索框有了焦点。
      expect(find.byType(SongsPage), findsOneWidget);
      final field = tester.widget<TextField>(searchField());
      expect(field.focusNode?.hasFocus, isTrue);

      await f.finishInBody();
    });

    testWidgets('Esc：焦点在搜索框里时清空', (tester) async {
      final f = await fixtureWithRoot(tester);
      await pumpShell(tester, f, fakePlayerOverrides());

      await key(tester, LogicalKeyboardKey.keyF, control: true);
      await tester.enterText(searchField(), 'ab');
      expect(tester.widget<TextField>(searchField()).controller?.text, 'ab');

      await key(tester, LogicalKeyboardKey.escape);
      expect(tester.widget<TextField>(searchField()).controller?.text, '');

      await f.finishInBody();
    });

    testWidgets('焦点在搜索框里：空格/方向键归输入框，不动播放', (tester) async {
      final f = await fixtureWithRoot(tester);
      final player =
          FakePlayer(paths: (id) => id == '01' ? r'C:\x\01.wav' : null);
      await pumpShell(tester, f, player.overrides);
      await player.service.playQueue(['01']);
      await tester.pump();

      await key(tester, LogicalKeyboardKey.keyF, control: true);
      await tester.enterText(searchField(), 'ab');
      await tester.pump();

      await key(tester, LogicalKeyboardKey.space);
      await key(tester, LogicalKeyboardKey.arrowRight);
      await key(tester, LogicalKeyboardKey.arrowLeft);
      // ← 到了输入框：光标从末尾挪了一格。
      final controller = tester.widget<TextField>(searchField()).controller!;
      expect(controller.text, 'ab');
      expect(controller.selection.baseOffset, 1);

      await key(tester, LogicalKeyboardKey.arrowDown);
      expect(player.service.status, PlayerStatus.playing);
      expect(player.backend.seeks, isEmpty);
      expect(player.service.volume, 1.0);

      await f.finishInBody();
    });
  });
}
