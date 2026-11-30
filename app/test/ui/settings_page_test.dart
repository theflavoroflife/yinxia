// 设置页（§7.2）M5 收尾新增的几张卡：在线曲源 clientId、音质档位、
// 转码 ffmpeg 路径、启动扫描开关。对着**真的** AppConfig（systemTemp 落
// 盘）断言「改了 → config.json 里真的有」。
//
// 不加载 DLL：SettingsPage 只 watch FutureProvider（roots / stats /
// app.info），没有 coreClientProvider override 时它们进错误态——
// AsyncSectionView 有错误视图，页面照常 build，不影响这些卡的断言。
// 曲库目录/关于两块是 M2 既有行为，数据层早有覆盖，这里不重测。
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'package:yinxia/config/app_config.dart';
import 'package:yinxia/config/providers.dart';
import 'package:yinxia/features/settings/providers.dart';
import 'package:yinxia/ui/settings/settings_page.dart';

void main() {
  late Directory dir;
  late AppConfig config;

  setUp(() async {
    dir = Directory.systemTemp.createTempSync('yinxia_settings_test_');
    config = await AppConfig.load(dir.path);
  });

  tearDown(() {
    try {
      dir.deleteSync(recursive: true);
    } on FileSystemException {
      // Windows 句柄偶尔没松开，systemTemp 自己会清。
    }
  });

  Future<void> pumpPage(WidgetTester tester,
      {List<Override> overrides = const []}) async {
    // 800×2400 的竖长视口：整页 ListView 全量建行、全部可见——几张卡
    // 在默认 600px 视口里都在折叠线下，先滚后点容易点到滚走的目标上。
    tester.view.physicalSize = const Size(800, 2400);
    tester.view.devicePixelRatio = 1.0;
    await tester.pumpWidget(ProviderScope(
      overrides: [appConfigProvider.overrideWithValue(config), ...overrides],
      child: const MaterialApp(home: Scaffold(body: SettingsPage())),
    ));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
  }

  /// 卡片定位：拿卡里独有的文案找到那张 Card，再在卡里找按钮——两处
  /// 「保存」（曲源/转码）长一个样。
  Finder saveButtonIn(Finder cardText) => find.descendant(
        of: find.ancestor(of: cardText, matching: find.byType(Card)),
        matching: find.widgetWithText(FilledButton, '保存'),
      );

  testWidgets('在线曲源：填 clientId 保存进 config.json', (tester) async {
    await pumpPage(tester);

    await tester.enterText(
        find.widgetWithText(TextField, 'clientId'), 'abc-123');
    await tester.tap(saveButtonIn(find.text('Jamendo clientId')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));

    expect(config.jamendoClientId, 'abc-123');
    // 落盘也真的发生了：重新 load 读得回来。
    final reloaded = await AppConfig.load(dir.path);
    expect(reloaded.jamendoClientId, 'abc-123');
    expect(find.text('已保存。发现页可以用曲源了。'), findsOneWidget);
  });

  testWidgets('在线曲源：开关与优先级落盘（FR-2.7）', (tester) async {
    await pumpPage(tester);

    // 缺省 Jamendo 在前，第一行的上移按钮是灰的。
    final ups = find.widgetWithIcon(IconButton, Icons.arrow_upward);
    expect(tester.widget<IconButton>(ups.first).onPressed, isNull);

    await tester.tap(ups.last);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    expect(config.sourceOrder, ['archive', 'jamendo']);

    await tester.tap(find.widgetWithText(SwitchListTile, 'Internet Archive'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));

    final reloaded = await AppConfig.load(dir.path);
    expect(reloaded.sourceOrder, ['archive', 'jamendo']);
    expect(reloaded.sourceEnabled('archive'), isFalse);
    expect(reloaded.sourceEnabled('jamendo'), isTrue);
  });

  testWidgets('音质档位：默认优先无损，点紧凑写 compact', (tester) async {
    await pumpPage(tester);

    // 缺省 losslessFirst。
    expect(config.downloadQualityTier, 'losslessFirst');

    await tester.tap(find.text('紧凑'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));

    expect(config.downloadQualityTier, 'compact');
    final reloaded = await AppConfig.load(dir.path);
    expect(reloaded.downloadQualityTier, 'compact');
  });

  testWidgets('转码：填 ffmpeg 路径保存', (tester) async {
    await pumpPage(tester);

    await tester.enterText(
        find.widgetWithText(TextField, 'ffmpeg.exe 完整路径'),
        r'C:\tools\ffmpeg.exe');
    await tester.tap(saveButtonIn(find.text('ffmpeg 位置')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));

    expect(config.transcodeFfmpeg, r'C:\tools\ffmpeg.exe');
    final reloaded = await AppConfig.load(dir.path);
    expect(reloaded.transcodeFfmpeg, r'C:\tools\ffmpeg.exe');
  });

  testWidgets('启动扫描：默认开，关掉落盘', (tester) async {
    await pumpPage(tester);

    expect(config.scanOnStart, isTrue);

    // 按文案定位：桌面那张卡里也有一个 SwitchListTile（§7.6 托盘）。
    await tester.tap(find.widgetWithText(SwitchListTile, '启动时自动扫描'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));

    expect(config.scanOnStart, isFalse);
    final reloaded = await AppConfig.load(dir.path);
    expect(reloaded.scanOnStart, isFalse);
  });

  testWidgets('桌面：关窗缩到托盘默认开，关掉落盘（§7.6）', (tester) async {
    // 没有托盘可回来的平台上这张卡换成一句说明，开关不出现。
    if (!Platform.isWindows) {
      await pumpPage(tester);
      expect(find.text('当前平台没有系统托盘。'), findsOneWidget);
      return;
    }
    await pumpPage(tester);

    expect(config.closeToTray, isTrue);
    await tester.tap(find.widgetWithText(SwitchListTile, '关闭窗口时最小化到托盘'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));

    expect(config.closeToTray, isFalse);
    final reloaded = await AppConfig.load(dir.path);
    expect(reloaded.closeToTray, isFalse);
  });

  group('日志卡（M7 日志导出）', () {
    // 点「导出日志…」会开系统目录选择器（平台通道），testWidgets 里走
    // 不到那一步——搬运逻辑在 diagnostics_test 里按纯 IO 测，这里只测
    // 卡片的可用/禁用两个形态。
    Finder exportButton() =>
        find.widgetWithText(OutlinedButton, '导出日志…');

    testWidgets('app.info 给出 dataDir 时可导出', (tester) async {
      await pumpPage(tester, overrides: [
        appInfoProvider.overrideWith((ref) async => {'dataDir': dir.path}),
      ]);
      await tester.pump(const Duration(milliseconds: 100));

      expect(find.text('运行日志与崩溃记录'), findsOneWidget);
      final button =
          tester.widget<OutlinedButton>(exportButton());
      expect(button.onPressed, isNotNull);
    });

    testWidgets('核心没起来（app.info 失败）时按钮禁用', (tester) async {
      await pumpPage(tester);

      final button = tester.widget<OutlinedButton>(exportButton());
      expect(button.onPressed, isNull);
    });
  });
}
