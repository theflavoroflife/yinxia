// App 根（ui/app.dart 的 YinxiaApp）的 widget 用例：只测「核心没起来」分支
// （不加载真 DLL——那条链路 core_client_test.dart 已端到端测过）。正常分支
// （AppShell 各页）的用例在 test/ui/ 下，对着真核心 + 临时目录跑。
import 'package:flutter/services.dart' show SystemUiOverlayStyle;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'package:yinxia/config/app_config.dart' show AppThemeMode;
import 'package:yinxia/config/providers.dart' show themeModeProvider;
import 'package:yinxia/ui/app.dart';
import 'package:yinxia/ui/theme/theme.dart' show YxColors, YxPalette;

void main() {
  testWidgets('without a core the app shows the startup error card',
      (WidgetTester tester) async {
    // 真实 main 在 init 失败时必然带上 startupError（core==null 与
    // startupError==null 的组合在产品代码里不存在）；这里同样不 override
    // coreClientProvider——错误页根本不会碰它。
    // StateError 不是 const 构造，所以 ProviderScope 前面不能带 const。
    await tester.pumpWidget(ProviderScope(
      child: YinxiaApp(startupError: StateError('核心库没找到')),
    ));
    await tester.pumpAndSettle();

    expect(find.text('音匣'), findsOneWidget);
    expect(find.text('核心没起来'), findsOneWidget);
    // 错误页不该出现「添加音乐文件夹」：核心不在是错误，不是「曲库空」。
    expect(find.text('添加音乐文件夹'), findsNothing);
  });

  testWidgets('the error card carries the actual startup error',
      (WidgetTester tester) async {
    await tester.pumpWidget(const ProviderScope(
      child: YinxiaApp(startupError: '核心库 ABI 版本是 99，本 App 需要 1'),
    ));
    await tester.pumpAndSettle();

    expect(find.textContaining('ABI 版本是 99'), findsOneWidget);
  });

  testWidgets('没存过主题：整套界面是浅色的（§8.2 theme 的缺省）', (WidgetTester tester) async {
    // 不 override themeModeProvider：用的就是它自己的缺省，和 main 在
    // 「config 没存过主题」时注入的值（AppConfig.theme 的回退值）一致。
    await tester.pumpWidget(ProviderScope(
      child: YinxiaApp(startupError: StateError('核心库没找到')),
    ));
    await tester.pumpAndSettle();

    final context = tester.element(find.text('核心没起来'));
    expect(Theme.of(context).brightness, Brightness.light);
    expect(YxColors.of(context).background, YxPalette.light.background);
    // 状态栏跟着变浅：Android 的深色图标 + iOS 的深色字，底色就是窗口底色。
    // 导航栏不碰（null = 保持系统的样子）。
    final style = statusBarStyle(tester);
    expect(style.statusBarIconBrightness, Brightness.dark);
    expect(style.statusBarBrightness, Brightness.light);
    expect(style.statusBarColor, YxPalette.light.background);
    expect(style.systemNavigationBarColor, isNull);
    expect(style.systemNavigationBarIconBrightness, isNull);
  });

  // 深色单独一个用例：同一个 testWidgets 里第二次 pumpWidget 换 override
  // 不生效（design.md §15.7 陷阱 6）。
  testWidgets('config 里存过深色：照旧是深色，状态栏也是浅色图标', (WidgetTester tester) async {
    await tester.pumpWidget(ProviderScope(
      overrides: [
        themeModeProvider.overrideWith((_) => AppThemeMode.dark),
      ],
      child: YinxiaApp(startupError: StateError('核心库没找到')),
    ));
    await tester.pumpAndSettle();

    final context = tester.element(find.text('核心没起来'));
    expect(Theme.of(context).brightness, Brightness.dark);
    expect(YxColors.of(context).background, YxPalette.dark.background);
    final style = statusBarStyle(tester);
    expect(style.statusBarIconBrightness, Brightness.light);
    expect(style.statusBarBrightness, Brightness.dark);
    expect(style.statusBarColor, YxPalette.dark.background);
  });
}

/// App 根上那一层兜底的状态栏样式（ui/app.dart 的 `_statusBarStyle`）。页面
/// 里的 AppBar 也会带一层同类型的，最外面那个才是根上的。
SystemUiOverlayStyle statusBarStyle(WidgetTester tester) => tester
    .widget<AnnotatedRegion<SystemUiOverlayStyle>>(
      find.byType(AnnotatedRegion<SystemUiOverlayStyle>).first,
    )
    .value;
