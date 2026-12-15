// §10.2 的 widget 用例：空状态、列表行。和 repositories_test 一样对着
// **真的** libyinxia_core.dll 跑——UI 测试假核心等于拿同一份理解自证，
// （§10.2 的「不做 fake」立场对 UI 层同样成立）。没构建过核心的机器上
// 整组跳过。
//
// 收尾注意（core_test_util 的 CoreFixture.open 注释）：testWidgets 的
// FakeAsync 里 teardown 不会泵微任务，所以 fixture 不挂 addTearDown，
// 由本文件在 body 末尾显式收尾。
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'package:yinxia/features/library/data/library_repository.dart';
import 'package:yinxia/features/library/providers.dart';
import 'package:yinxia/ui/app_shell.dart';

import '../core_test_util.dart';
import '../fake_player.dart';

void main() {
  group('AppShell / songs page',
      skip: coreLibraryAvailable ? null : kNoCoreLibraryReason, () {
    Future<CoreFixture> scannedFixture(WidgetTester tester,
        {int tracks = 2}) async {
      final f = await CoreFixture.open(registerTeardown: false);
      for (var i = 1; i <= tracks; i++) {
        writeWav(f.sub('music/One/${i.toString().padLeft(2, '0')}.wav'));
      }
      if (tracks > 0) {
        final repo = LibraryRepository(f.core);
        await repo.addRoot(f.sub('music'));
        await repo.startScan();
        await pumpUntilScanFinishes(tester, f.core);
      }
      return f;
    }

    Future<void> pumpShell(WidgetTester tester, CoreFixture f) async {
      await tester.pumpWidget(ProviderScope(
        overrides: [
          coreClientProvider.overrideWithValue(f.core),
          ...fakePlayerOverrides(),
        ],
        child: const MaterialApp(home: AppShell()),
      ));
      // 不用无参 pumpAndSettle：默认超时 10 分钟。200ms 步进、1 秒墙钟
      // 上限，足够所有微任务级联跑完。
      await tester.pumpAndSettle(
        const Duration(milliseconds: 200),
        EnginePhase.sendSemanticsUpdate,
        const Duration(seconds: 1),
      );
    }

    testWidgets('空库显示首启空状态（§7.4）', (tester) async {
      final f = await scannedFixture(tester, tracks: 0);
      await pumpShell(tester, f);

      expect(find.text('曲库还是空的'), findsOneWidget);
      expect(find.text('添加音乐文件夹'), findsOneWidget);
      // 空状态不该冒出表头和「没有匹配」——那是「有库没结果」的形态。
      expect(find.text('没有匹配的曲目'), findsNothing);

      await f.finishInBody();
    });

    testWidgets('扫描完的曲目出现在列表里（标题回退到文件名）', (tester) async {
      final f = await scannedFixture(tester);
      await pumpShell(tester, f);

      // 标签是空的：标题回退到文件名（§14.4）。
      expect(find.text('01'), findsOneWidget);
      expect(find.text('02'), findsOneWidget);
      expect(find.text('音乐库'), findsWidgets);
      expect(find.textContaining('本机'), findsNWidgets(2));
      expect(find.text('本地音乐'), findsNothing);
      expect(find.text('曲库还是空的'), findsNothing);

      await f.finishInBody();
    });

    testWidgets('点表头「标题」按标题排序，再点一次反转', (tester) async {
      final f = await scannedFixture(tester);
      await pumpShell(tester, f);

      double topOf(String text) => tester.getTopLeft(find.text(text)).dy;

      // 默认按添加时间倒序，两首几乎同时入库、顺序不保证；这里只验
      // 「点表头后变标题序、再点一次反转」这个确定行为。
      await tester.tap(find.text('标题'));
      await tester.pumpAndSettle(
        const Duration(milliseconds: 200),
        EnginePhase.sendSemanticsUpdate,
        const Duration(seconds: 1),
      );
      // 标题升序（字符串序）："01" < "02"。
      expect(topOf('01'), lessThan(topOf('02')));

      await tester.tap(find.text('标题'));
      await tester.pumpAndSettle(
        const Duration(milliseconds: 200),
        EnginePhase.sendSemanticsUpdate,
        const Duration(seconds: 1),
      );
      expect(topOf('02'), lessThan(topOf('01')));

      await f.finishInBody();
    });

    testWidgets('手机竖屏：不出桌面表头，排序走搜索框旁的菜单', (tester) async {
      tester.view.physicalSize = const Size(1200, 2400); // 400×800 逻辑
      addTearDown(tester.view.reset);
      final f = await scannedFixture(tester);
      await pumpShell(tester, f);

      expect(find.text('格式'), findsNothing);
      expect(find.text('01'), findsOneWidget);

      double topOf(String text) => tester.getTopLeft(find.text(text)).dy;
      Future<void> sortBy(String label) async {
        await tester.tap(find.byTooltip('排序'));
        await tester.pumpAndSettle(
          const Duration(milliseconds: 100),
          EnginePhase.sendSemanticsUpdate,
          const Duration(seconds: 1),
        );
        await tester.tap(find.text(label).last);
        await tester.pumpAndSettle(
          const Duration(milliseconds: 200),
          EnginePhase.sendSemanticsUpdate,
          const Duration(seconds: 1),
        );
      }

      await sortBy('标题');
      expect(topOf('01'), lessThan(topOf('02')));
      await sortBy('标题');
      expect(topOf('02'), lessThan(topOf('01')));

      await f.finishInBody();
    });

    testWidgets('手机竖屏：专辑网格卡片不溢出（之前溢出 67px）', (tester) async {
      tester.view.physicalSize = const Size(1200, 2400); // 400×800 逻辑
      addTearDown(tester.view.reset);
      final f = await scannedFixture(tester);
      await pumpShell(tester, f);

      await tester.tap(find.text('专辑'));
      await tester.pumpAndSettle(
        const Duration(milliseconds: 200),
        EnginePhase.sendSemanticsUpdate,
        const Duration(seconds: 1),
      );
      // RenderFlex 溢出会作为 FlutterError 让用例直接失败；这里再确认
      // 卡片真的画出来了（不是空网格侥幸过关）。「2 首」有两处：卡片自己的
      // 元信息，和「音乐库」标题行里的曲目数。
      expect(find.textContaining('2 首'), findsNWidgets(2));
      // 无专辑标签的散曲：卡片标题给「未知专辑」，不是一行空白。
      expect(find.text('未知专辑'), findsOneWidget);
      expect(tester.takeException(), isNull);

      await f.finishInBody();
    });

    testWidgets('宽屏：「每日随机」按钮切换随机列表与默认顺序', (tester) async {
      final f = await scannedFixture(tester);
      await pumpShell(tester, f);

      expect(find.text('每日随机'), findsOneWidget);
      await tester.tap(find.text('每日随机'));
      await tester.pumpAndSettle(
        const Duration(milliseconds: 200),
        EnginePhase.sendSemanticsUpdate,
        const Duration(seconds: 1),
      );
      expect(find.byTooltip('当前为今日随机顺序，点击恢复默认顺序'), findsOneWidget);
      expect(find.text('01'), findsOneWidget);
      expect(find.text('02'), findsOneWidget);

      // 再点一次退出每日随机，恢复默认顺序。
      await tester.tap(find.text('每日随机'));
      await tester.pumpAndSettle(
        const Duration(milliseconds: 200),
        EnginePhase.sendSemanticsUpdate,
        const Duration(seconds: 1),
      );
      expect(find.byTooltip('当前为今日随机顺序，点击恢复默认顺序'), findsNothing);

      await f.finishInBody();
    });
  });
}
