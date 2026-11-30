// §10.2 的 M6 widget 用例：转换对话框对着**真的** libyinxia_core.dll
// 跑端到端（和 songs_page_test 同一立场：UI 测试假核心等于自证）。
// ffmpeg 用构建树里那个假的（core_test_util 的 fakeFfmpegPath），经
// transcodeFfmpegPathProvider 注入——跑不跑得过不取决于机器装没装
// 真 ffmpeg。找不到假 ffmpeg 的机器整组跳过。
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'package:yinxia/features/library/data/library_repository.dart';
import 'package:yinxia/features/library/providers.dart';
import 'package:yinxia/features/transcode/providers.dart';
import 'package:yinxia/ui/app_shell.dart';

import '../core_test_util.dart';
import '../fake_player.dart';

void main() {
  final fakeFfmpeg = fakeFfmpegPath;
  group('AppShell / transcode dialog',
      skip: coreLibraryAvailable && fakeFfmpeg != null
          ? null
          : '没找到核心库或构建树里的假 ffmpeg，先 `cmake --build build`', () {
    Future<CoreFixture> scannedFixture(WidgetTester tester) async {
      final f = await CoreFixture.open(registerTeardown: false);
      for (var i = 1; i <= 2; i++) {
        writeWav(f.sub('music/One/${i.toString().padLeft(2, '0')}.wav'));
      }
      final repo = LibraryRepository(f.core);
      await repo.addRoot(f.sub('music'));
      await repo.startScan();
      for (var i = 0; i < 400; i++) {
        final status = await f.core.call('library.scan.status');
        if (status['running'] != true) break;
        await tester.pump(const Duration(milliseconds: 50));
      }
      return f;
    }

    Future<void> pumpShell(WidgetTester tester, CoreFixture f) async {
      tester.view.physicalSize = const Size(1400, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      await tester.pumpWidget(ProviderScope(
        overrides: [
          coreClientProvider.overrideWithValue(f.core),
          transcodeFfmpegPathProvider.overrideWithValue(fakeFfmpeg),
          ...fakePlayerOverrides(),
        ],
        child: const MaterialApp(home: AppShell()),
      ));
      await tester.pumpAndSettle(
        const Duration(milliseconds: 200),
        EnginePhase.sendSemanticsUpdate,
        const Duration(seconds: 1),
      );
    }

    Future<void> settle(WidgetTester tester) => tester.pumpAndSettle(
          const Duration(milliseconds: 200),
          EnginePhase.sendSemanticsUpdate,
          const Duration(seconds: 2),
        );

    testWidgets('从歌曲行转换格式：表单 → 进度 → 完成总结', (tester) async {
      final f = await scannedFixture(tester);
      await pumpShell(tester, f);

      // 第一行的 ⋯ →「转换格式…」。
      await tester.tap(find.byIcon(Icons.more_vert).first);
      await settle(tester);
      await tester.tap(find.text('转换格式…'));
      await settle(tester);

      // 表单：格式三选、FLAC 默认（压缩级别可见）、开始按钮。
      expect(find.text('FLAC'), findsOneWidget);
      expect(find.text('压缩级别'), findsOneWidget);
      expect(find.text('输出目录：自动推导'), findsOneWidget);

      // 选 MP3 → 质量档出现（默认 320k），开始。
      await tester.tap(find.text('MP3'));
      await settle(tester);
      expect(find.text('质量'), findsOneWidget);
      await tester.tap(find.text('开始转换'));

      // 不能 settle：跑起来之后的进度条是无限动画，pumpAndSettle 永远
      // 等不到静止。而且 FakeAsync 不会泵 NativeCallable 事件（核心的
      // progress/done 回调走的是原生端口消息）——每个循环里先
      // runAsync 让真实事件循环转一圈收事件，再 pump 送帧重绘。
      // （订阅先于 start 的缓冲回放，正是 _RunTracker 要防的整场错过。）
      var finished = false;
      for (var i = 0; i < 100; i++) {
        await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 50)));
        await tester.pump();
        if (find.text('完成').evaluate().isNotEmpty) {
          finished = true;
          break;
        }
      }
      expect(finished, isTrue);
      // 假 ffmpeg 的约定：一个输入文件（单曲入口）成功一个。
      expect(find.textContaining('成功 1 · 跳过 0 · 失败 0'), findsOneWidget);
      expect(find.text('打开输出目录'), findsOneWidget);

      // 关闭回到歌曲页。
      await tester.tap(find.text('关闭'));
      await settle(tester);
      expect(find.text('完成'), findsNothing);

      await f.finishInBody();
    });
  });
}
