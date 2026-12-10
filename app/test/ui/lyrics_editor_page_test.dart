// 编辑歌词的整页（design.md §6.2「改歌词」）：页面自己只管界面——存到哪、
// 怎么存由交进来的回调决定，所以这里不碰文件；末尾对着真核心走一遍
// 「播放页 → 编辑歌词 → 保存 → 歌词区换成新的」。
// 存哪儿、初始文本的细目在 test/features/lyrics/lyrics_edits_test；
// 歌词区空状态的「添加歌词」入口在 test/ui/lyrics_view_test。
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:yinxia/core/models/track.dart';
import 'package:yinxia/features/library/data/library_repository.dart';
import 'package:yinxia/features/library/providers.dart' show coreClientProvider;
import 'package:yinxia/features/lyrics/lyrics_edits.dart';
import 'package:yinxia/features/lyrics/lyrics_service.dart';
import 'package:yinxia/features/lyrics/providers.dart'
    show lyricsOnlineProvider, lyricsServiceProvider;
import 'package:yinxia/platform/desktop_host.dart' show desktopHostProvider;
import 'package:yinxia/playback/player_providers.dart' show nowPlayingProvider;
import 'package:yinxia/ui/playback/lyrics_editor_page.dart';
import 'package:yinxia/ui/playback/lyrics_view.dart';
import 'package:yinxia/ui/playback/player_page.dart';

import '../core_test_util.dart';
import '../fake_desktop_host.dart';
import '../fake_player.dart';
import '../features/lyrics/fakes.dart';

const _initialText = '[00:01.00]Hello\n';

String fieldText(WidgetTester tester) =>
    tester.widget<TextField>(find.byType(TextField)).controller!.text;

FilledButton saveButton(WidgetTester tester) =>
    tester.widget<FilledButton>(find.widgetWithText(FilledButton, '保存'));

Finder get _editor => find.byType(LyricsEditorPage);

void main() {
  group('页面本身', () {
    /// 推一个按钮进去，点它打开编辑器；回一个列表，记着每次关掉页面时
    /// 带回的提示。
    Future<List<Object?>> pumpEditor(
      WidgetTester tester, {
      required Future<String?> Function(String) onSave,
      String initialText = _initialText,
      String? secondaryLabel,
      Future<String> Function()? onSecondary,
      String? secondaryConfirm,
      Size size = const Size(1000, 700),
    }) async {
      tester.view.physicalSize = size;
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final results = <Object?>[];
      await tester.pumpWidget(MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (context) => Center(
              child: TextButton(
                onPressed: () async {
                  results.add(await Navigator.of(context).push<String>(
                    MaterialPageRoute<String>(
                      builder: (_) => LyricsEditorPage(
                        title: 'Someone Like You',
                        subtitle: 'Adele',
                        where: '保存后写回歌曲旁边的 .lrc',
                        initialText: initialText,
                        onSave: onSave,
                        secondaryLabel: secondaryLabel,
                        onSecondary: onSecondary,
                        secondaryConfirm: secondaryConfirm,
                      ),
                    ),
                  ));
                },
                child: const Text('打开'),
              ),
            ),
          ),
        ),
      ));
      await tester.tap(find.text('打开'));
      await tester.pumpAndSettle();
      return results;
    }

    testWidgets('页首写歌名和存到哪儿，文本框里是初始文本；没改过时「保存」是灰的', (tester) async {
      await pumpEditor(tester, onSave: (_) async => 'ok');
      expect(find.text('编辑歌词'), findsOneWidget);
      expect(find.text('Someone Like You'), findsOneWidget);
      expect(find.text('Adele · 保存后写回歌曲旁边的 .lrc'), findsOneWidget);
      expect(find.textContaining('每行开头写时间'), findsOneWidget);
      expect(fieldText(tester), _initialText);
      expect(saveButton(tester).onPressed, isNull);
      // 没给次要动作就没有这个按钮。
      expect(find.text('删除歌词文件'), findsNothing);
      expect(find.text('恢复原歌词'), findsNothing);
    });

    testWidgets('改了「保存」才亮；改回原样又灰', (tester) async {
      await pumpEditor(tester, onSave: (_) async => 'ok');
      await tester.enterText(find.byType(TextField), '$_initialText\n');
      await tester.pump();
      expect(saveButton(tester).onPressed, isNotNull);

      await tester.enterText(find.byType(TextField), _initialText);
      await tester.pump();
      expect(saveButton(tester).onPressed, isNull);
    });

    testWidgets('保存：文本框里的内容原样交给回调，页面关掉、带回那句提示', (tester) async {
      final saved = <String>[];
      final results = await pumpEditor(tester, onSave: (text) async {
        saved.add(text);
        return '已保存到歌曲旁边';
      });
      const edited = '$_initialText[00:05.00]from the other side\n';
      await tester.enterText(find.byType(TextField), edited);
      await tester.pump();
      await tester.tap(find.text('保存'));
      await tester.pumpAndSettle();

      expect(saved, [edited]);
      expect(_editor, findsNothing);
      expect(results, ['已保存到歌曲旁边']);
    });

    testWidgets('不收的那份：原因写在文本框下面，页面不关，「保存」还能点', (tester) async {
      var attempts = 0;
      await pumpEditor(tester, onSave: (_) async {
        attempts++;
        throw const LyricsEditRejected('歌词是空的，没有保存。');
      });
      const edited = '$_initialText\n';
      await tester.enterText(find.byType(TextField), edited);
      await tester.pump();
      await tester.tap(find.text('保存'));
      await tester.pumpAndSettle();

      expect(attempts, 1);
      expect(_editor, findsOneWidget);
      expect(find.text('歌词是空的，没有保存。'), findsOneWidget);
      expect(fieldText(tester), edited); // 写的内容还在
      expect(saveButton(tester).onPressed, isNotNull);
    });

    testWidgets('用户在保存途中自己取消（回调回 null）：页面不关，也不报错', (tester) async {
      await pumpEditor(tester, onSave: (_) async => null);
      await tester.enterText(find.byType(TextField), '$_initialText\n');
      await tester.pump();
      await tester.tap(find.text('保存'));
      await tester.pumpAndSettle();

      expect(_editor, findsOneWidget);
      expect(find.text('没保存成功，稍后再试'), findsNothing);
      expect(saveButton(tester).onPressed, isNotNull);
    });

    testWidgets('别的错（目录写不进去之类）：说一声，页面不关', (tester) async {
      await pumpEditor(tester,
          onSave: (_) async => throw StateError('disk full'));
      await tester.enterText(find.byType(TextField), '$_initialText\n');
      await tester.pump();
      await tester.tap(find.text('保存'));
      await tester.pumpAndSettle();

      expect(_editor, findsOneWidget);
      expect(find.text('没保存成功，稍后再试'), findsOneWidget);
    });

    testWidgets('Esc：没改过直接关；改过先问，可以继续编辑，也可以放弃', (tester) async {
      final results = await pumpEditor(tester, onSave: (_) async => 'ok');
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      expect(_editor, findsNothing);
      expect(results, [null]);

      // 再打开，这次改一句之后按 Esc。
      await tester.tap(find.text('打开'));
      await tester.pumpAndSettle();
      const edited = '$_initialText\n';
      await tester.enterText(find.byType(TextField), edited);
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      expect(find.text('还有没保存的改动，关闭之后就没有了。'), findsOneWidget);

      await tester.tap(find.text('继续编辑'));
      await tester.pumpAndSettle();
      expect(find.byType(AlertDialog), findsNothing);
      expect(fieldText(tester), edited);

      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      await tester.tap(find.text('放弃'));
      await tester.pumpAndSettle();
      expect(_editor, findsNothing);
      expect(results, [null, null]); // 什么都没存
    });

    testWidgets('标题栏的返回键：改过之后也要先问', (tester) async {
      await pumpEditor(tester, onSave: (_) async => 'ok');
      await tester.enterText(find.byType(TextField), '$_initialText\n');
      await tester.pump();
      await tester.tap(find.byType(BackButton));
      await tester.pumpAndSettle();
      expect(find.text('还有没保存的改动，关闭之后就没有了。'), findsOneWidget);
      expect(_editor, findsOneWidget);
    });

    testWidgets('Ctrl+S 保存：文本原样交给回调，文本框里不会多出字符', (tester) async {
      final saved = <String>[];
      await pumpEditor(tester, onSave: (text) async {
        saved.add(text);
        return '已保存';
      });
      const edited = '$_initialText[00:05.00]from the other side';
      await tester.enterText(find.byType(TextField), edited);
      await tester.pump();
      await tester.sendKeyDownEvent(LogicalKeyboardKey.control);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyS);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.control);
      await tester.pumpAndSettle();

      expect(saved, [edited]);
      expect(_editor, findsNothing);
    });

    testWidgets('没改过的时候按 Ctrl+S：不存、页面不关', (tester) async {
      final saved = <String>[];
      await pumpEditor(tester, onSave: (text) async {
        saved.add(text);
        return '已保存';
      });
      await tester.sendKeyDownEvent(LogicalKeyboardKey.control);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyS);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.control);
      await tester.pumpAndSettle();

      expect(saved, isEmpty);
      expect(_editor, findsOneWidget);
    });

    testWidgets('次要动作：先问一声，取消了什么都不做；确认了才做，页面关掉', (tester) async {
      var reverted = 0;
      final results = await pumpEditor(
        tester,
        onSave: (_) async => 'ok',
        secondaryLabel: '恢复原歌词',
        secondaryConfirm: '丢掉在音匣里改过的这份，回到原来的歌词？',
        onSecondary: () async {
          reverted++;
          return '已恢复原来的歌词';
        },
      );
      expect(find.text('恢复原歌词'), findsOneWidget);

      await tester.tap(find.text('恢复原歌词'));
      await tester.pumpAndSettle();
      expect(find.text('丢掉在音匣里改过的这份，回到原来的歌词？'), findsOneWidget);
      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();
      expect(reverted, 0);
      expect(_editor, findsOneWidget);

      await tester.tap(find.text('恢复原歌词'));
      await tester.pumpAndSettle();
      // 对话框里「是」那个按钮就叫这个动作的名字。
      await tester.tap(find.widgetWithText(FilledButton, '恢复原歌词'));
      await tester.pumpAndSettle();
      expect(reverted, 1);
      expect(_editor, findsNothing);
      expect(results, ['已恢复原来的歌词']);
    });

    testWidgets('次要动作没做成：说一声，页面不关', (tester) async {
      await pumpEditor(
        tester,
        onSave: (_) async => 'ok',
        secondaryLabel: '删除歌词文件',
        // 没给要问的话就直接做。
        onSecondary: () async => throw const FileSystemException('busy'),
      );
      await tester.tap(find.text('删除歌词文件'));
      await tester.pumpAndSettle();
      expect(_editor, findsOneWidget);
      expect(find.text('没做成，稍后再试'), findsOneWidget);
    });

    testWidgets('手机那么窄：页首和按钮都摆得下', (tester) async {
      await pumpEditor(
        tester,
        onSave: (_) async => 'ok',
        secondaryLabel: '删除歌词文件',
        onSecondary: () async => '已删除',
        size: const Size(360, 640),
      );
      expect(tester.takeException(), isNull);
      expect(find.text('编辑歌词'), findsOneWidget);
      expect(find.text('Adele · 保存后写回歌曲旁边的 .lrc'), findsOneWidget);
      expect(find.text('删除歌词文件'), findsOneWidget);
      expect(find.widgetWithText(FilledButton, '保存'), findsOneWidget);
    });
  });

  group('播放页标题栏的「编辑歌词」', () {
    Future<void> pumpPage(WidgetTester tester, FakePlayer player,
        {required Track? current}) async {
      tester.view.physicalSize = const Size(1200, 800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(ProviderScope(
        overrides: [
          ...player.overrides,
          nowPlayingProvider.overrideWith((ref) async => current),
        ],
        child: const MaterialApp(home: PlayerPage()),
      ));
      if (current != null) {
        await player.service.playQueue([current.id]);
      }
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
    }

    testWidgets('在播的是库里的歌：有这个按钮', (tester) async {
      await pumpPage(tester, FakePlayer(paths: (id) => '/music/$id.mp3'),
          current: fakeTrack());
      expect(find.byTooltip('编辑歌词'), findsOneWidget);
    });

    testWidgets('没在播：没有这个按钮', (tester) async {
      await pumpPage(tester, FakePlayer(), current: null);
      expect(find.byTooltip('编辑歌词'), findsNothing);
    });
  });

  // 真核心走一遍整条路：播放页 → 编辑歌词 → 文本框里是 .lrc 的原文 → 改
  // 一句 → 保存写回文件 → 歌词区重读。核心的调用只在页面自己的 provider
  // 和保存的回调里发生；runAsync 里只点按钮、等界面，不直接调核心（调过
  // 之后 FakeAsync 这边的 core.call 会挂住，design.md §15.7 陷阱 9）。
  group('对着真核心', skip: coreLibraryAvailable ? null : kNoCoreLibraryReason, () {
    /// 事件驱动的等待（§15.7 陷阱 3、15）：runAsync 让真实时间走一会儿，pump
    /// 送帧。只等「出现了什么」——路由的进出场动画要假时间才走，页面
    /// 「从树里消失」得另外按固定步长推进假时间。
    Future<bool> waitFor(WidgetTester tester, Finder finder) async {
      for (var i = 0; i < 100; i++) {
        await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 50)));
        await tester.pump();
        if (finder.evaluate().isNotEmpty) return true;
      }
      return false;
    }

    testWidgets('编辑歌词 → 保存：写回歌曲旁边的 .lrc，歌词区换成新的', (tester) async {
      tester.view.physicalSize = const Size(1200, 800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final f = await CoreFixture.open(registerTeardown: false);
      final sep = Platform.pathSeparator;
      final music = f.sub('music');
      writeWav('$music${sep}Hello.wav', durationMs: 3000);
      final lrc = File('$music${sep}Hello.lrc')
        ..writeAsStringSync('[ti:Hello]\n[00:01.00]local line\n');
      final repo = LibraryRepository(f.core);
      await repo.addRoot(music);
      await repo.startScan();
      await pumpUntilScanFinishes(tester, f.core);
      final id = (await repo.queryTracks()).items.single.id;

      final player = FakePlayer(paths: (_) => '$music${sep}Hello.wav');
      await tester.pumpWidget(ProviderScope(
        overrides: [
          coreClientProvider.overrideWithValue(f.core),
          ...player.overrides,
          // 只看本地这条线：不去找在线歌词。
          lyricsOnlineProvider.overrideWithValue(false),
        ],
        child: const MaterialApp(home: PlayerPage()),
      ));
      await player.service.playQueue([id]);

      expect(await waitFor(tester, find.text('local line')), isTrue);
      expect(find.byTooltip('编辑歌词'), findsOneWidget);

      await tester.runAsync(() => tester.tap(find.byTooltip('编辑歌词')));
      expect(await waitFor(tester, _editor), isTrue);
      // 进场动画走完再点上面的东西（动画里整页还偏在右边）。
      await tester.pumpAndSettle();

      // 文本框里是文件的原文，标签也在。
      expect(fieldText(tester), '[ti:Hello]\n[00:01.00]local line\n');
      expect(find.text('删除歌词文件'), findsOneWidget); // 旁边有 .lrc
      await tester.enterText(find.byType(TextField),
          '[ti:Hello]\n[00:01.00]local line\n[00:03.00]new line\n');
      await tester.pump();
      await tester.runAsync(() => tester.tap(find.text('保存')));
      // 写文件、问核心都要走真实时间；提示一出来就是存完了。
      expect(await waitFor(tester, find.text('已保存到歌曲旁边')), isTrue);
      // 编辑页还在退场动画里。露出来的播放页上唱片在转，pumpAndSettle
      // 停不下来（§15.7）：用固定步长把退场和提示的进场走完。
      await tester.pump(const Duration(milliseconds: 500));
      await tester.pump();

      expect(lrc.readAsStringSync(),
          '[ti:Hello]\n[00:01.00]local line\n[00:03.00]new line');
      expect(find.text('已保存到歌曲旁边'), findsOneWidget);
      expect(_editor, findsNothing);
      // 歌词区重读过：多出来的那句在了。
      expect(await waitFor(tester, find.text('new line')), isTrue);
      expect(find.text('local line'), findsOneWidget);

      // SnackBar 的自动消失定时器别留给框架报「还有 timer」。
      await tester.pump(const Duration(seconds: 5));
      await tester.pump(const Duration(seconds: 1));
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.runAsync(f.finishInBody);
    });

    // 手机上就是这样：窄屏的播放页默认显示唱片、歌词区不在树里，也没有
    // 桌面宿主——悬浮歌词那条线（currentLyricsProvider）也没人盯着歌词。
    // 桌面上就算窗口很窄，悬浮歌词的控制器也会先把歌词找好，所以要拿不支持
    // 的宿主把那条线掐掉，才测得到「打开编辑器的时候才去找」。
    testWidgets('手机（歌词区还没建、没人去找在线歌词）：点「编辑歌词」才去找，文本框里是找到的那份，不是空白',
        (tester) async {
      tester.view.physicalSize = const Size(390, 780);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final f = await CoreFixture.open(registerTeardown: false);
      final sep = Platform.pathSeparator;
      final music = f.sub('music');
      // 旁边不放 .lrc：本地没有歌词，靠在线找。
      writeWav('$music${sep}Hello.wav', durationMs: 3000);
      final repo = LibraryRepository(f.core);
      await repo.addRoot(music);
      await repo.startScan();
      await pumpUntilScanFinishes(tester, f.core);
      final id = (await repo.queryTracks()).items.single.id;

      final host = FakeDesktopHost(supported: false);
      addTearDown(host.close);
      final provider = FakeLyricsProvider((_) async => onlineText(kFakeLrc));
      final player = FakePlayer(paths: (_) => '$music${sep}Hello.wav');
      await tester.pumpWidget(ProviderScope(
        overrides: [
          coreClientProvider.overrideWithValue(f.core),
          ...player.overrides,
          desktopHostProvider.overrideWithValue(host),
          lyricsServiceProvider.overrideWith(
            (ref) async => OnlineLyricsService(
              cache: MemoryLyricsCache(),
              providers: [provider],
              parse: simpleParse,
            ),
          ),
        ],
        child: const MaterialApp(home: PlayerPage()),
      ));
      await player.service.playQueue([id]);
      await tester.pump();
      // 显示的是唱片：歌词区不在树里，没人去找在线歌词。
      expect(find.byType(LyricsView), findsNothing);
      expect(find.byTooltip('编辑歌词'), findsNothing); // 曲目还没解析出来
      expect(provider.calls, isEmpty);
      // 曲目是异步解析出来的：等按钮出来。
      expect(await waitFor(tester, find.byTooltip('编辑歌词')), isTrue);
      expect(provider.calls, isEmpty);

      await tester.runAsync(() => tester.tap(find.byTooltip('编辑歌词')));
      expect(await waitFor(tester, _editor), isTrue);
      await tester.pumpAndSettle();
      // 打开编辑器的时候才去找；找回来的那份就是文本框里的初始文本
      // （以前这里读到的是「还没有」，文本框是空白）。
      expect(provider.calls, hasLength(1));
      expect(fieldText(tester), '[00:01.00]Hello\n[00:03.00]world\n');
      expect(find.text('删除歌词文件'), findsNothing); // 歌曲旁边没有 .lrc

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.runAsync(f.finishInBody);
    });
  });
}
