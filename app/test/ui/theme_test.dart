// §7.3 / §8.2 theme：深浅两套都从 YxPalette 来，页面用 YxColors.of(context) 取；
// 没带扩展的 MaterialApp 退回深色那套。
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:yinxia/ui/theme/theme.dart';

void main() {
  test('深浅两套各自带着自己的调色板，亮度对得上', () {
    final dark = buildYxDarkTheme();
    final light = buildYxLightTheme();
    expect(dark.brightness, Brightness.dark);
    expect(light.brightness, Brightness.light);
    // ThemeData 把扩展按类型存，取出来的是同一套值（是不是同一个对象不重要）。
    expect(dark.extension<YxPalette>()?.background, YxPalette.dark.background);
    expect(
        light.extension<YxPalette>()?.background, YxPalette.light.background);
    // scaffold / 卡片 / 输入框底色都从调色板走，不是写死的。
    expect(dark.scaffoldBackgroundColor, YxPalette.dark.background);
    expect(light.scaffoldBackgroundColor, YxPalette.light.background);
    expect(light.cardTheme.color, YxPalette.light.card);
    // 输入框底是那层 6% 的底纹，不是卡片白。
    expect(light.inputDecorationTheme.fillColor, YxPalette.light.fill);
    // 主色两套是同一个品牌红（网易云的路数，2026-12-02），靠 onPrimary 都是
    // 白保证对比；浅色那套的正文色是深灰蓝，次级文字比深色那套暗。
    expect(YxPalette.light.primary, YxPalette.dark.primary);
    expect(YxPalette.light.onPrimary, Colors.white);
    expect(YxPalette.dark.onPrimary, Colors.white);
    expect(YxPalette.light.textPrimary.computeLuminance() < 0.1, isTrue);
    // 次级文字是同一个色的 60% 透明（亮度算法不看透明度，比的是 a）。
    expect(YxPalette.light.textSecondary.a,
        lessThan(YxPalette.light.textPrimary.a));
    expect(YxPalette.light.textSecondary.a, moreOrLessEquals(0.6));
  });

  testWidgets('YxColors.of 跟着主题走；没扩展退回深色', (tester) async {
    late YxPalette fromLight;
    late YxPalette fromBare;
    await tester.pumpWidget(MaterialApp(
      theme: buildYxLightTheme(),
      home: Builder(
        builder: (context) {
          fromLight = YxColors.of(context);
          return const SizedBox();
        },
      ),
    ));
    expect(fromLight.background, YxPalette.light.background);
    // MaterialApp 里是 AnimatedTheme：换主题要等动画播完再读。
    await tester.pumpAndSettle();
    await tester.pumpWidget(MaterialApp(
      home: Builder(
        builder: (context) {
          fromBare = YxColors.of(context);
          return const SizedBox();
        },
      ),
    ));
    await tester.pumpAndSettle();
    expect(fromBare.background, YxPalette.dark.background);
  });
}
