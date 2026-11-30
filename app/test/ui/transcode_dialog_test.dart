// §10.2 的 M6 widget 用例：转换对话框对着**真的** libyinxia_core.dll
// 跑端到端（和 songs_page_test 同一立场：UI 测试假核心等于自证）。
// ffmpeg 用构建树里那个假的（core_test_util 的 fakeFfmpegPath），经
// transcodeFfmpegPathProvider 注入——跑不跑得过不取决于机器装没装
// 真 ffmpeg。找不到假 ffmpeg 的机器整组跳过。
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'package:yinxia/config/app_config.dart';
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

    testWidgets('默认值取 config.json 上次的选择，开始后写回', (tester) async {
      final f = await scannedFixture(tester);
      // 真文件版 AppConfig（systemTemp）：对话框的默认值来自它，
      // 「开始转换」后把这次的选择写回它。
      final dir = Directory.systemTemp.createTempSync('yinxia_tcfg_test_');
      addTearDown(() {
        try {
          dir.deleteSync(recursive: true);
        } on FileSystemException {
          // 句柄偶尔没松开，systemTemp 自己会清。
        }
      });
      final config = await AppConfig.load(dir.path);
      config.transcodeFormat = 'mp3';
      config.transcodeQuality = '256k';
      await config.save();
      final player = FakePlayer();
      tester.view.physicalSize = const Size(1400, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      await tester.pumpWidget(ProviderScope(
        overrides: [
          coreClientProvider.overrideWithValue(f.core),
          transcodeFfmpegPathProvider.overrideWithValue(fakeFfmpeg),
          ...player.overridesWith(config),
        ],
        child: const MaterialApp(home: AppShell()),
      ));
      await settle(tester);

      // 第一行的 ⋯ →「转换格式…」。
      await tester.tap(find.byIcon(Icons.more_vert).first);
      await settle(tester);
      await tester.tap(find.text('转换格式…'));
      await settle(tester);

      // config 里的上次选择是 mp3：对话框直接开在 MP3 上（质量档可见，
      // FLAC 的压缩级别不出现）。
      expect(find.text('质量'), findsOneWidget);
      expect(find.text('压缩级别'), findsNothing);

      // 换成 FLAC 再开始：写回的应该是 flac。
      await tester.tap(find.text('FLAC'));
      await settle(tester);
      expect(find.text('压缩级别'), findsOneWidget);
      await tester.tap(find.text('开始转换'));

      // 事件泵法同上一条用例（FakeAsync 不泵 NativeCallable）。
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

      // 写回 config.json（内存 + 盘上）。FLAC 不动 quality 字段（§8.2 的
      // 语义：质量只属于有损档）。
      expect(config.transcodeFormat, 'flac');
      expect(config.transcodeQuality, '256k');
      final reloaded = await AppConfig.load(dir.path);
      expect(reloaded.transcodeFormat, 'flac');
      expect(reloaded.transcodeQuality, '256k');

      await f.finishInBody();
    });

    testWidgets('导出到 Walkman：格式锁 FLAC，目录必选，记住上次的设备目录（FR-3.13）', (tester) async {
      final f = await scannedFixture(tester);
      final dir = Directory.systemTemp.createTempSync('yinxia_walkman_test_');
      addTearDown(() {
        try {
          dir.deleteSync(recursive: true);
        } on FileSystemException {
          // 句柄偶尔没松开，systemTemp 自己会清。
        }
      });
      final config = await AppConfig.load(dir.path);
      final player = FakePlayer();
      tester.view.physicalSize = const Size(1400, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      await tester.pumpWidget(ProviderScope(
        overrides: [
          coreClientProvider.overrideWithValue(f.core),
          transcodeFfmpegPathProvider.overrideWithValue(fakeFfmpeg),
          ...player.overridesWith(config),
        ],
        child: const MaterialApp(home: AppShell()),
      ));
      await settle(tester);

      Future<void> openDialog() async {
        await tester.tap(find.byIcon(Icons.more_vert).first);
        await settle(tester);
        await tester.tap(find.text('转换格式…'));
        await settle(tester);
      }

      FilledButton startButton() => tester
          .widget<FilledButton>(find.widgetWithText(FilledButton, '开始转换'));

      // 没导出过：开关一开，格式三选消失，目录没选之前「开始」是灰的。
      await openDialog();
      await tester.tap(find.text('导出到 Walkman'));
      await settle(tester);
      expect(find.text('MP3'), findsNothing);
      expect(find.text('压缩级别'), findsOneWidget);
      expect(find.text('选 Walkman 上的 MUSIC 文件夹'), findsOneWidget);
      expect(startButton().onPressed, isNull);
      await tester.tap(find.text('取消'));
      await settle(tester);

      // 上次导出过、目录还在：开关一开就带上，直接能开始。
      final device = Directory('${dir.path}${Platform.pathSeparator}MUSIC')
        ..createSync();
      config.transcodeWalkmanDir = device.path;
      await openDialog();
      await tester.tap(find.text('导出到 Walkman'));
      await settle(tester);
      expect(find.text(device.path), findsOneWidget);
      expect(startButton().onPressed, isNotNull);
      await tester.tap(find.text('开始转换'));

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
      // 产出在设备目录下、按 艺术家/专辑 两级放（walkman 预设的目录结构）。
      final outputs = device
          .listSync(recursive: true)
          .whereType<File>()
          .map((e) => e.path.substring(device.path.length + 1))
          .toList();
      expect(outputs, hasLength(1));
      expect(outputs.single.split(Platform.pathSeparator), hasLength(3));
      expect(outputs.single, endsWith('.flac'));
      // Walkman 是一次性用途：不改平时格式的记忆。
      expect(config.transcodeFormat, 'flac');
      expect((await AppConfig.load(dir.path)).transcodeWalkmanDir, device.path);

      await f.finishInBody();
    });
  });
}
