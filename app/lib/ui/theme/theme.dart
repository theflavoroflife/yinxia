// §7.3 的视觉规范落成 ThemeData。token 集中在这一个文件里，不许把色值散落进
// 各个页面。2026-12-01 起有深浅两套：页面里**不要**直接引用某一套的色值，用
// `YxColors.of(context).xxx`（ThemeExtension），跟 ThemeMode 走。
//
// 字体走系统默认（§7.3：Windows 用 Microsoft YaHei UI，Flutter 的默认
// 字体栈在 Windows 上会命中它），不自带字体文件。

import 'package:material_ui/material_ui.dart';

/// §7.3 的色彩 token。名字对着表格里的行取，别发明新叫法。做成 ThemeExtension
/// 是为了让同一套名字在深浅两套里各取各的值；[YxColors.of] 是取它的捷径。
class YxPalette extends ThemeExtension<YxPalette> {
  const YxPalette({
    required this.background,
    required this.card,
    required this.overlay,
    required this.menu,
    required this.primary,
    required this.onPrimary,
    required this.textPrimary,
    required this.textSecondary,
    required this.danger,
  });

  /// 深色（v1 唯一主题时的那套值，原样保留）。
  static const dark = YxPalette(
    background: Color(0xFF121216),
    card: Color(0xFF1B1B22),
    overlay: Color(0xFF232330),
    menu: Color(0xFF232330),
    primary: Color(0xFF31C27C),
    onPrimary: Colors.black,
    textPrimary: Color(0xFFEDEDF0),
    textSecondary: Color(0xFF8C8C99),
    danger: Color(0xFFE5484D),
  );

  /// 浅色。主色比深色那套压暗一档（0xFF31C27C 在白底上对比度不够），次级文字
  /// 压到 4.5:1 以上；overlay 是浅底上「浮起来一层」的意思（分隔线 / 弹层 /
  /// 输入框），所以比卡片还暗一点，和深色那套的方向相反。
  static const light = YxPalette(
    background: Color(0xFFF5F5F7),
    card: Color(0xFFFFFFFF),
    overlay: Color(0xFFE9E9EF),
    menu: Color(0xFFFFFFFF),
    primary: Color(0xFF1E9E66),
    onPrimary: Colors.white,
    textPrimary: Color(0xFF1A1A1F),
    textSecondary: Color(0xFF6A6A75),
    danger: Color(0xFFD63A3F),
  );

  final Color background;
  final Color card;
  final Color overlay;

  /// 弹层（菜单 / 下拉）的底色：深色下和 overlay 一样，浅色下用卡片白——浅灰
  /// 当菜单底太脏。
  final Color menu;
  final Color primary;
  final Color onPrimary;
  final Color textPrimary;
  final Color textSecondary;
  final Color danger;

  @override
  YxPalette copyWith({
    Color? background,
    Color? card,
    Color? overlay,
    Color? menu,
    Color? primary,
    Color? onPrimary,
    Color? textPrimary,
    Color? textSecondary,
    Color? danger,
  }) {
    return YxPalette(
      background: background ?? this.background,
      card: card ?? this.card,
      overlay: overlay ?? this.overlay,
      menu: menu ?? this.menu,
      primary: primary ?? this.primary,
      onPrimary: onPrimary ?? this.onPrimary,
      textPrimary: textPrimary ?? this.textPrimary,
      textSecondary: textSecondary ?? this.textSecondary,
      danger: danger ?? this.danger,
    );
  }

  @override
  YxPalette lerp(ThemeExtension<YxPalette>? other, double t) {
    if (other is! YxPalette) return this;
    return YxPalette(
      background: Color.lerp(background, other.background, t)!,
      card: Color.lerp(card, other.card, t)!,
      overlay: Color.lerp(overlay, other.overlay, t)!,
      menu: Color.lerp(menu, other.menu, t)!,
      primary: Color.lerp(primary, other.primary, t)!,
      onPrimary: Color.lerp(onPrimary, other.onPrimary, t)!,
      textPrimary: Color.lerp(textPrimary, other.textPrimary, t)!,
      textSecondary: Color.lerp(textSecondary, other.textSecondary, t)!,
      danger: Color.lerp(danger, other.danger, t)!,
    );
  }
}

/// 页面里取色的入口：`YxColors.of(context).textSecondary`。没有扩展（比如
/// 测试里裸 pump 了没带主题的 MaterialApp）退回深色那套，不炸。
abstract final class YxColors {
  static YxPalette of(BuildContext context) =>
      Theme.of(context).extension<YxPalette>() ?? YxPalette.dark;
}

/// §7.3 的圆角：卡片 10 / 按钮 8 / 封面 8。
abstract final class YxRadii {
  static const card = Radius.circular(10);
  static const button = Radius.circular(8);
  static const cover = Radius.circular(8);
}

/// §7.3 的行高：桌面 40 / 移动 56（最小触控 48）。列表行统一从这里取，
/// 别在页面里写裸数字。
abstract final class YxRowHeight {
  static const desktop = 40.0;
  static const touch = 56.0;
}

/// 深色主题。
ThemeData buildYxDarkTheme() => buildYxTheme(YxPalette.dark);

/// 浅色主题（P2，2026-12-01）。
ThemeData buildYxLightTheme() => buildYxTheme(YxPalette.light);

ThemeData buildYxTheme(YxPalette p) {
  final scheme = ColorScheme(
    brightness: p.background.computeLuminance() < 0.5
        ? Brightness.dark
        : Brightness.light,
    primary: p.primary,
    onPrimary: p.onPrimary,
    secondary: p.primary,
    onSecondary: p.onPrimary,
    surface: p.card,
    onSurface: p.textPrimary,
    surfaceContainerHighest: p.overlay,
    error: p.danger,
    onError: Colors.white,
  );
  return ThemeData(
    brightness: scheme.brightness,
    colorScheme: scheme,
    scaffoldBackgroundColor: p.background,
    fontFamilyFallback: const ['Microsoft YaHei UI', 'Noto Sans CJK SC'],
    extensions: [p],
    cardTheme: CardThemeData(
      color: p.card,
      elevation: 0,
      shape: const RoundedRectangleBorder(
          borderRadius: BorderRadius.all(YxRadii.card)),
    ),
    listTileTheme: ListTileThemeData(iconColor: p.textSecondary),
    dividerTheme: DividerThemeData(color: p.overlay, thickness: 1),
    navigationRailTheme: NavigationRailThemeData(
      backgroundColor: p.background,
      indicatorColor: p.overlay,
      selectedIconTheme: IconThemeData(color: p.primary),
      selectedLabelTextStyle: TextStyle(color: p.primary),
      unselectedIconTheme: IconThemeData(color: p.textSecondary),
      unselectedLabelTextStyle: TextStyle(color: p.textSecondary),
    ),
    progressIndicatorTheme: ProgressIndicatorThemeData(
      color: p.primary,
      linearTrackColor: p.overlay,
    ),
    inputDecorationTheme: InputDecorationTheme(
      filled: true,
      fillColor: p.card,
      hintStyle: TextStyle(color: p.textSecondary),
      border: const OutlineInputBorder(
        borderRadius: BorderRadius.all(YxRadii.button),
        borderSide: BorderSide.none,
      ),
      contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
      isDense: true,
    ),
    popupMenuTheme: PopupMenuThemeData(color: p.menu),
    tooltipTheme: TooltipThemeData(decoration: BoxDecoration(color: p.overlay)),
    snackBarTheme: SnackBarThemeData(backgroundColor: p.overlay),
  );
}
