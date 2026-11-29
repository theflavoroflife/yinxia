// §7.3 的视觉规范落成 ThemeData。v1 只有深色主题；token 集中在这一个
// 文件里，浅色主题（P2）到时候换表就行，不许把色值散落进各个页面。
//
// 字体走系统默认（§7.3：Windows 用 Microsoft YaHei UI，Flutter 的默认
// 字体栈在 Windows 上会命中它），不自带字体文件。

import 'package:material_ui/material_ui.dart';

/// §7.3 的色彩 token。名字对着表格里的行取，别发明新叫法。
abstract final class YxColors {
  static const background = Color(0xFF121216);
  static const card = Color(0xFF1B1B22);
  static const overlay = Color(0xFF232330);

  static const primary = Color(0xFF31C27C);

  static const textPrimary = Color(0xFFEDEDF0);
  static const textSecondary = Color(0xFF8C8C99);

  static const danger = Color(0xFFE5484D);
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

/// 深色主题（v1 唯一主题）。
ThemeData buildYxDarkTheme() {
  const scheme = ColorScheme.dark(
    primary: YxColors.primary,
    onPrimary: Colors.black,
    secondary: YxColors.primary,
    onSecondary: Colors.black,
    surface: YxColors.card,
    onSurface: YxColors.textPrimary,
    surfaceContainerHighest: YxColors.overlay,
    error: YxColors.danger,
    onError: Colors.white,
  );
  return ThemeData(
    brightness: Brightness.dark,
    colorScheme: scheme,
    scaffoldBackgroundColor: YxColors.background,
    fontFamilyFallback: const ['Microsoft YaHei UI', 'Noto Sans CJK SC'],
    cardTheme: const CardThemeData(
      color: YxColors.card,
      elevation: 0,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.all(YxRadii.card)),
    ),
    listTileTheme: const ListTileThemeData(
      iconColor: YxColors.textSecondary,
    ),
    dividerTheme: const DividerThemeData(color: YxColors.overlay, thickness: 1),
    navigationRailTheme: const NavigationRailThemeData(
      backgroundColor: YxColors.background,
      indicatorColor: YxColors.overlay,
      selectedIconTheme: IconThemeData(color: YxColors.primary),
      selectedLabelTextStyle: TextStyle(color: YxColors.primary),
      unselectedIconTheme: IconThemeData(color: YxColors.textSecondary),
      unselectedLabelTextStyle: TextStyle(color: YxColors.textSecondary),
    ),
    progressIndicatorTheme: const ProgressIndicatorThemeData(
      color: YxColors.primary,
      linearTrackColor: YxColors.overlay,
    ),
    inputDecorationTheme: const InputDecorationTheme(
      filled: true,
      fillColor: YxColors.card,
      hintStyle: TextStyle(color: YxColors.textSecondary),
      border: OutlineInputBorder(
        borderRadius: BorderRadius.all(YxRadii.button),
        borderSide: BorderSide.none,
      ),
      contentPadding: EdgeInsets.symmetric(horizontal: 12, vertical: 8),
      isDense: true,
    ),
    popupMenuTheme: const PopupMenuThemeData(color: YxColors.overlay),
    tooltipTheme: const TooltipThemeData(decoration: BoxDecoration(color: YxColors.overlay)),
    snackBarTheme: const SnackBarThemeData(backgroundColor: YxColors.overlay),
  );
}
