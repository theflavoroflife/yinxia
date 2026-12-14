// 网页那一支的设置页（design.md §23.4）：只有外观、解除配对、关于三块。
// 主题切换写回配置；解除配对先问一句再交给 unpairProvider（这里给假的）。
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:yinxia/app_version.dart';
import 'package:yinxia/config/app_config.dart';
import 'package:yinxia/config/providers.dart';
import 'package:yinxia/features/settings/providers.dart';
import 'package:yinxia/ui/settings/web_settings_page.dart';
import 'package:yinxia/ui/theme/theme.dart';

const _appInfo = {'name': '音匣核心', 'abiVersion': '3'};

Widget _app({
  AppConfig? config,
  bool showHeading = false,
  List<Override> overrides = const [],
}) =>
    ProviderScope(
      overrides: [
        appConfigProvider.overrideWithValue(config ?? AppConfig.forTesting()),
        themeModeProvider.overrideWith((_) => AppThemeMode.system),
        appInfoProvider.overrideWith((ref) async => _appInfo),
        ...overrides,
      ],
      child: MaterialApp(
        theme: buildYxLightTheme(),
        home: Scaffold(body: SettingsPage(showHeading: showHeading)),
      ),
    );

void main() {
  testWidgets('三块内容：外观、网页访问、关于（电脑上那个核心）', (tester) async {
    await tester.pumpWidget(_app());
    await tester.pump();

    expect(find.text('外观'), findsOneWidget);
    expect(find.text('网页访问'), findsOneWidget);
    expect(find.text('关于'), findsOneWidget);
    expect(find.text('音匣 $appVersion'), findsOneWidget);
    expect(find.text('音匣核心'), findsOneWidget);
    // 窄屏是壳推上来的二级页，AppBar 自己有标题。
    expect(find.text('设置'), findsNothing);
  });

  testWidgets('宽屏从侧栏进来时自带标题', (tester) async {
    await tester.pumpWidget(_app(showHeading: true));

    expect(find.text('设置'), findsOneWidget);
  });

  testWidgets('选主题：改 StateProvider，也写进配置', (tester) async {
    final config = AppConfig.forTesting();
    await tester.pumpWidget(_app(config: config));
    await tester.pump();

    await tester.tap(find.text('深色'));
    await tester.pump();

    final container =
        ProviderScope.containerOf(tester.element(find.byType(SettingsPage)));
    expect(container.read(themeModeProvider), AppThemeMode.dark);
    expect(config.theme, AppThemeMode.dark);
  });

  testWidgets('解除配对：先问一句；「取消」什么都不做，确认了才交给 unpairProvider', (tester) async {
    var unpaired = 0;
    await tester.pumpWidget(_app(
        overrides: [unpairProvider.overrideWithValue(() async => unpaired++)]));
    await tester.pump();

    await tester.tap(find.text('解除配对…'));
    await tester.pumpAndSettle();
    expect(find.text('解除配对？'), findsOneWidget);

    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(unpaired, 0);
    expect(find.text('解除配对？'), findsNothing);

    await tester.tap(find.text('解除配对…'));
    await tester.pumpAndSettle();
    // 对话框里的按钮没有省略号，和入口的「解除配对…」不是同一个字。
    await tester.tap(find.text('解除配对'));
    await tester.pumpAndSettle();
    expect(unpaired, 1);
  });

  testWidgets('没接 unpairProvider 就点了：提示失败，不崩', (tester) async {
    await tester.pumpWidget(_app());
    await tester.pump();

    await tester.tap(find.text('解除配对…'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('解除配对'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));

    expect(find.textContaining('解除配对失败：'), findsOneWidget);
  });
}
