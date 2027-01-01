// §7.3 的视觉规范落成 ThemeData。token 集中在这一个文件里，不许把色值散落进
// 各个页面。2026-12-01 起有深浅两套；2026-12-02 整套按网易云音乐 2.10 桌面端的
// 设计语言重定（用户要求「界面风格向网易云靠拢」，design.md §7.3 落地注）：
//   · 色板取自它的主题令牌表——主色 #FF3A3A，文字是带一点蓝的深灰 #283248，
//     次级文字 / 分隔线 / 底纹都是它按透明度分出来的梯度（60% / 40% / 10% /
//     6%），窗口底色 #F7F9FC、卡片纯白；深色一套同理（文字白、底色 #13131A）；
//   · 字号比 Material 默认紧凑一档（正文 14 / 13，标题 22 / 16 / 14）；
//   · 形状：卡片和封面 10，控件 8，主按钮是药丸。
// 这里只有色值和尺寸，没有搬它的任何图标 / 图片。
//
// 页面里**不要**直接引用某一套的色值，用 `YxColors.of(context).xxx`
// （ThemeExtension），跟 ThemeMode 走。
//
// 字体走系统默认（Windows 上拉丁字形是 Segoe UI，中文回落到 Microsoft
// YaHei UI），不自带字体文件。

import 'package:material_ui/material_ui.dart';

/// §7.3 的色彩 token。做成 ThemeExtension 是为了让同一套名字在深浅两套里
/// 各取各的值；[YxColors.of] 是取它的捷径。
class YxPalette extends ThemeExtension<YxPalette> {
  const YxPalette({
    required this.background,
    required this.card,
    required this.overlay,
    required this.menu,
    required this.primary,
    required this.primaryGradientEnd,
    required this.onPrimary,
    required this.textPrimary,
    required this.textSecondary,
    required this.textTertiary,
    required this.divider,
    required this.fill,
    required this.hover,
    required this.link,
    required this.danger,
    required this.warning,
    required this.toast,
    required this.onToast,
  });

  /// 深色。
  static const dark = YxPalette(
    background: Color(0xFF13131A),
    card: Color(0xFF1B1B24),
    // overlay：浅色下是「比卡片暗一点的底纹」，深色下反过来——比卡片亮一点。
    overlay: Color(0x14FFFFFF),
    menu: Color(0xFF1F1F29),
    primary: Color(0xFFFF3A3A),
    primaryGradientEnd: Color(0xFFFC3B5B),
    onPrimary: Colors.white,
    textPrimary: Colors.white,
    textSecondary: Color(0x99FFFFFF),
    textTertiary: Color(0x66FFFFFF),
    divider: Color(0x26FFFFFF),
    fill: Color(0x0FFFFFFF),
    hover: Color(0x14FFFFFF),
    link: Color(0xFF789EF0),
    danger: Color(0xFFFF5A5A),
    warning: Color(0xFFFFC53D),
    toast: Color(0xFF34343E),
    onToast: Colors.white,
  );

  /// 浅色。
  static const light = YxPalette(
    background: Color(0xFFF7F9FC),
    card: Color(0xFFFFFFFF),
    overlay: Color(0x0F283248),
    menu: Color(0xFFFFFFFF),
    primary: Color(0xFFFF3A3A),
    primaryGradientEnd: Color(0xFFFC3B5B),
    onPrimary: Colors.white,
    textPrimary: Color(0xFF283248),
    textSecondary: Color(0x99283248),
    textTertiary: Color(0x66283248),
    divider: Color(0x1A283248),
    fill: Color(0x0F283248),
    hover: Color(0xFFFFFFFF),
    link: Color(0xFF5975B2),
    danger: Color(0xFFFC3D49),
    warning: Color(0xFFE09A1B),
    toast: Color(0xFF2D2D38),
    onToast: Colors.white,
  );

  /// 窗口底色（内容区铺在这上面）。
  final Color background;

  /// 卡片、弹层、播放栏的底色。
  final Color card;

  /// 比卡片「深 / 亮一层的底纹」：输入框、开关轨道、占位块。老名字留着
  /// （页面里到处在用），语义同 [fill] 的加强版。
  final Color overlay;

  /// 弹层（菜单 / 下拉）的底色。
  final Color menu;
  final Color primary;

  /// 主按钮渐变的另一头（主色 → 这个，约 243°）。
  final Color primaryGradientEnd;
  final Color onPrimary;
  final Color textPrimary;

  /// 次级文字、图标：正文色 60%。
  final Color textSecondary;

  /// 三级：序号、占位、禁用：正文色 40%。
  final Color textTertiary;

  /// 分隔线、描边：正文色 10%（深色 15%）。
  final Color divider;

  /// 控件底纹（悬停行、标签底、搜索框）：正文色 6%（深色 8%）。
  final Color fill;

  /// 列表行悬停：浅色下内容区是 #F7F9FC，行悬停变成白色（浮起来）；
  /// 深色下是白色 8%。
  final Color hover;

  /// 可点的次要文字（艺术家 / 专辑那一类链接）。
  final Color link;
  final Color danger;

  /// 「要注意但没坏」：同步卡全部位置连不上时的黄色状态（design.md §19.10.10）。
  final Color warning;

  /// 提示条（SnackBar / Tooltip）的底色和它的前景：两套都用深灰底白字。
  final Color toast;
  final Color onToast;

  /// 主按钮 / 强调块的底色渐变。
  LinearGradient get primaryGradient => LinearGradient(
        begin: Alignment.topLeft,
        end: Alignment.bottomRight,
        colors: [primary, primaryGradientEnd],
      );

  @override
  YxPalette copyWith({
    Color? background,
    Color? card,
    Color? overlay,
    Color? menu,
    Color? primary,
    Color? primaryGradientEnd,
    Color? onPrimary,
    Color? textPrimary,
    Color? textSecondary,
    Color? textTertiary,
    Color? divider,
    Color? fill,
    Color? hover,
    Color? link,
    Color? danger,
    Color? warning,
    Color? toast,
    Color? onToast,
  }) {
    return YxPalette(
      background: background ?? this.background,
      card: card ?? this.card,
      overlay: overlay ?? this.overlay,
      menu: menu ?? this.menu,
      primary: primary ?? this.primary,
      primaryGradientEnd: primaryGradientEnd ?? this.primaryGradientEnd,
      onPrimary: onPrimary ?? this.onPrimary,
      textPrimary: textPrimary ?? this.textPrimary,
      textSecondary: textSecondary ?? this.textSecondary,
      textTertiary: textTertiary ?? this.textTertiary,
      divider: divider ?? this.divider,
      fill: fill ?? this.fill,
      hover: hover ?? this.hover,
      link: link ?? this.link,
      danger: danger ?? this.danger,
      warning: warning ?? this.warning,
      toast: toast ?? this.toast,
      onToast: onToast ?? this.onToast,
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
      primaryGradientEnd:
          Color.lerp(primaryGradientEnd, other.primaryGradientEnd, t)!,
      onPrimary: Color.lerp(onPrimary, other.onPrimary, t)!,
      textPrimary: Color.lerp(textPrimary, other.textPrimary, t)!,
      textSecondary: Color.lerp(textSecondary, other.textSecondary, t)!,
      textTertiary: Color.lerp(textTertiary, other.textTertiary, t)!,
      divider: Color.lerp(divider, other.divider, t)!,
      fill: Color.lerp(fill, other.fill, t)!,
      hover: Color.lerp(hover, other.hover, t)!,
      link: Color.lerp(link, other.link, t)!,
      danger: Color.lerp(danger, other.danger, t)!,
      warning: Color.lerp(warning, other.warning, t)!,
      toast: Color.lerp(toast, other.toast, t)!,
      onToast: Color.lerp(onToast, other.onToast, t)!,
    );
  }
}

/// 页面里取色的入口：`YxColors.of(context).textSecondary`。没有扩展（比如
/// 测试里裸 pump 了没带主题的 MaterialApp）退回深色那套，不炸。
abstract final class YxColors {
  static YxPalette of(BuildContext context) =>
      Theme.of(context).extension<YxPalette>() ?? YxPalette.dark;
}

/// 播放页的唱片材质。浅色主题里唱片也保留深色纹理。
abstract final class YxVinyl {
  static const shell = Color(0xFF121318);
  static const edge = Color(0xFF2D2E38);
  static const shadow = Color(0x6606060C);
  static const groove = Color(0x555A5C70);
  static const reflection = Color(0x36747A96);
  static const halo = Color(0x1CFFFFFF);
  static const armWhite = Color(0xFFF3F4F7);
  static const armShadow = Color(0x55000000);
  static const armPin = Color(0xFF2A2B36);
  static const labelFallback = Color(0xFF2A2630);
}

/// 移动窄屏沉浸式播放页（仿网易云黑胶氛围底色）令牌。
abstract final class YxPlayerAtmosphere {
  static const bgTop = Color(0xFF4F2229);
  static const bgMid = Color(0xFF34181E);
  static const bgBottom = Color(0xFF1A1015);
  static const radialGlow = Color(0x28FF5C5C);
  static const textPrimary = Colors.white;
  static const textSecondary = Color(0xA8FFFFFF);
  static const textTertiary = Color(0x78FFFFFF);
  static const sliderActiveStart = Color(0xB8FFFFFF);
  static const sliderActive = Color(0xF5FFFFFF);
  static const sliderInactive = Color(0x2EFFFFFF);
  static const sliderThumb = Color(0xFFFFFFFF);
  static const sliderThumbGlow = Color(0x40FFFFFF);
  static const sliderThumbShadow = Color(0x66000000);
  static const scrubBadgeBg = Color(0xE025141A);
  static const scrubBadgeBorder = Color(0x36FFFFFF);
  static const playRingBorder = Color(0x52FFFFFF);
  static const playRingFill = Color(0x18FFFFFF);
}

/// 手机端「我的」页那一排图标入口的圆底色（design.md §7.1 落地注「手机端
/// 重排」）。网易云手机端的每个入口是一个颜色的圆底图标，图标本身是它的
/// 插画——这里不搬它的图，换成 Material 图标配自己定的色值（橙 / 绿 / 蓝，
/// 「我喜欢的」直接用主色）。深浅两套通用。
abstract final class YxEntryTints {
  /// 最近播放。
  static const recent = Color(0xFFFF9A3D);

  /// 下载。
  static const download = Color(0xFF37C58F);

  /// 设置。
  static const settings = Color(0xFF5B8DEF);
}

/// §7.3 的圆角：卡片 / 封面 10，控件 8，小封面 6，药丸。
abstract final class YxRadii {
  static const card = Radius.circular(10);
  static const button = Radius.circular(8);
  static const cover = Radius.circular(10);
  static const coverSmall = Radius.circular(6);
  static const pill = StadiumBorder();
}

/// §7.3 的行高：桌面 40 / 移动 56（最小触控 48）。列表行统一从这里取，
/// 别在页面里写裸数字。歌曲表那种带头图的行另算（songs_page.dart）。
abstract final class YxRowHeight {
  static const desktop = 40.0;
  static const touch = 56.0;
}

/// 桌面壳的几条尺寸（§7.1 落地注）：侧栏宽、顶栏高、播放栏高。
abstract final class YxShell {
  static const sidebarWidth = 200.0;
  static const topBarHeight = 56.0;
  static const playerBarHeight = 80.0;
}

/// 深色主题。
ThemeData buildYxDarkTheme() => buildYxTheme(YxPalette.dark);

/// 浅色主题（P2，2026-12-01）。
ThemeData buildYxLightTheme() => buildYxTheme(YxPalette.light);

/// 宽屏播放详情给歌词留出更易读的字号；其他页面沿用各自的正文尺寸。
ThemeData buildPlayerLyricsTheme(ThemeData theme) => theme.copyWith(
      textTheme: theme.textTheme.copyWith(
        bodyLarge: theme.textTheme.bodyLarge?.copyWith(fontSize: 18),
        bodyMedium: theme.textTheme.bodyMedium?.copyWith(fontSize: 15),
        bodySmall: theme.textTheme.bodySmall?.copyWith(fontSize: 13),
      ),
    );

ThemeData buildYxTheme(YxPalette p) {
  final dark = p.background.computeLuminance() < 0.5;
  final scheme = ColorScheme(
    brightness: dark ? Brightness.dark : Brightness.light,
    primary: p.primary,
    onPrimary: p.onPrimary,
    secondary: p.link,
    onSecondary: Colors.white,
    // tonal 按钮 / 选中的导航指示：主色 8% 的底 + 主色字。
    secondaryContainer: p.primary.withValues(alpha: 0.08),
    onSecondaryContainer: p.primary,
    surface: p.card,
    onSurface: p.textPrimary,
    onSurfaceVariant: p.textSecondary,
    surfaceContainerLowest: p.background,
    surfaceContainerLow: p.card,
    surfaceContainer: p.card,
    surfaceContainerHigh: p.card,
    surfaceContainerHighest: p.overlay,
    // M3 给抬升的表面叠主色薄雾，这里整套是扁平的，不要。
    surfaceTint: Colors.transparent,
    outline: p.divider,
    outlineVariant: p.divider,
    error: p.danger,
    onError: Colors.white,
  );

  // 字号梯度（比 Material 默认紧凑一档）：正文 14 / 13 / 12，标题 22 / 16 /
  // 14，按钮 14 / 12。
  final base = ThemeData(brightness: scheme.brightness, useMaterial3: true);
  final t = base.textTheme;
  final textTheme = TextTheme(
    displayLarge: t.displayLarge,
    displayMedium: t.displayMedium,
    displaySmall: t.displaySmall,
    headlineLarge: t.headlineLarge,
    headlineMedium:
        t.headlineMedium?.copyWith(fontSize: 24, fontWeight: FontWeight.w600),
    headlineSmall:
        t.headlineSmall?.copyWith(fontSize: 20, fontWeight: FontWeight.w600),
    // 页面大标题。
    titleLarge:
        t.titleLarge?.copyWith(fontSize: 22, fontWeight: FontWeight.w600),
    titleMedium:
        t.titleMedium?.copyWith(fontSize: 16, fontWeight: FontWeight.w600),
    titleSmall:
        t.titleSmall?.copyWith(fontSize: 14, fontWeight: FontWeight.w500),
    bodyLarge: t.bodyLarge?.copyWith(fontSize: 14, height: 1.5),
    bodyMedium: t.bodyMedium?.copyWith(fontSize: 13, height: 1.5),
    bodySmall: t.bodySmall?.copyWith(fontSize: 12, height: 1.4),
    labelLarge:
        t.labelLarge?.copyWith(fontSize: 14, fontWeight: FontWeight.w500),
    labelMedium:
        t.labelMedium?.copyWith(fontSize: 12, fontWeight: FontWeight.w500),
    labelSmall:
        t.labelSmall?.copyWith(fontSize: 11, fontWeight: FontWeight.w500),
  );

  const rounded =
      RoundedRectangleBorder(borderRadius: BorderRadius.all(YxRadii.button));
  const pill = StadiumBorder();

  ButtonStyle navButton(Color fg) => ButtonStyle(
        foregroundColor: WidgetStateProperty.resolveWith(
            (s) => s.contains(WidgetState.disabled) ? p.textTertiary : fg),
        overlayColor: WidgetStatePropertyAll(p.fill),
        shape: const WidgetStatePropertyAll(rounded),
        padding:
            const WidgetStatePropertyAll(EdgeInsets.symmetric(horizontal: 10)),
        minimumSize: const WidgetStatePropertyAll(Size(32, 32)),
      );

  return ThemeData(
    brightness: scheme.brightness,
    colorScheme: scheme,
    scaffoldBackgroundColor: p.background,
    canvasColor: p.background,
    appBarTheme: AppBarTheme(
      backgroundColor: p.background,
      foregroundColor: p.textPrimary,
      elevation: 0,
      scrolledUnderElevation: 0,
      surfaceTintColor: Colors.transparent,
      centerTitle: false,
      titleTextStyle: textTheme.titleMedium?.copyWith(color: p.textPrimary),
    ),
    fontFamilyFallback: const ['Microsoft YaHei UI', 'Noto Sans CJK SC'],
    extensions: [p],
    textTheme: textTheme,
    // 悬停 / 按压 / 聚焦一律是那层 6% 的底纹：Material 默认是主色薄雾。
    hoverColor: p.fill,
    highlightColor: p.fill,
    focusColor: p.fill,
    splashColor: p.fill,
    cardTheme: CardThemeData(
      color: p.card,
      elevation: 0,
      surfaceTintColor: Colors.transparent,
      shape: RoundedRectangleBorder(
        borderRadius: const BorderRadius.all(Radius.circular(12)),
        side: BorderSide(
          color: p.divider.withValues(
            alpha: scheme.brightness == Brightness.dark ? 0.55 : 0.45,
          ),
          width: 0.75,
        ),
      ),
    ),
    listTileTheme: ListTileThemeData(
      iconColor: p.textSecondary,
      textColor: p.textPrimary,
      titleTextStyle: textTheme.bodyLarge,
      subtitleTextStyle: textTheme.bodySmall?.copyWith(color: p.textSecondary),
      minLeadingWidth: 24,
      horizontalTitleGap: 12,
      shape: const RoundedRectangleBorder(
          borderRadius: BorderRadius.all(YxRadii.button)),
    ),
    dividerTheme: DividerThemeData(
      color: p.divider.withValues(alpha: 0.65),
      thickness: 1,
      space: 1,
    ),
    // 手机端的底部 Tab（§7.1 落地注「手机端重排」）：网易云手机端的底栏没有
    // Material 那颗「药丸」，选中项只是图标和字变成主色；高度也比默认的 80 矮。
    navigationBarTheme: NavigationBarThemeData(
      backgroundColor: p.card,
      surfaceTintColor: Colors.transparent,
      indicatorColor: Colors.transparent,
      height: 56,
      labelTextStyle: WidgetStateProperty.resolveWith((s) =>
          textTheme.labelMedium?.copyWith(
              color: s.contains(WidgetState.selected)
                  ? p.primary
                  : p.textSecondary)),
      iconTheme: WidgetStateProperty.resolveWith((s) => IconThemeData(
          size: 22,
          color:
              s.contains(WidgetState.selected) ? p.primary : p.textSecondary)),
    ),
    progressIndicatorTheme: ProgressIndicatorThemeData(
      color: p.primary,
      linearTrackColor: p.divider,
      circularTrackColor: p.divider,
    ),
    inputDecorationTheme: InputDecorationTheme(
      filled: true,
      fillColor: p.fill,
      hintStyle: textTheme.bodyMedium?.copyWith(color: p.textTertiary),
      border: const OutlineInputBorder(
        borderRadius: BorderRadius.all(YxRadii.button),
        borderSide: BorderSide.none,
      ),
      contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      isDense: true,
      // 前后缀图标默认各占 48 见方，带放大镜的搜索框会被撑成一方块；
      // 收到 36，整框 36 高。
      prefixIconConstraints: const BoxConstraints(minWidth: 44, minHeight: 36),
      suffixIconConstraints: const BoxConstraints(minWidth: 36, minHeight: 36),
    ),
    filledButtonTheme: FilledButtonThemeData(
      style: ButtonStyle(
        backgroundColor: WidgetStatePropertyAll(p.primary),
        foregroundColor: WidgetStatePropertyAll(p.onPrimary),
        overlayColor:
            WidgetStatePropertyAll(p.onPrimary.withValues(alpha: 0.12)),
        elevation: const WidgetStatePropertyAll(0),
        padding:
            const WidgetStatePropertyAll(EdgeInsets.symmetric(horizontal: 20)),
        minimumSize: const WidgetStatePropertyAll(Size(72, 36)),
        shape: const WidgetStatePropertyAll(pill),
        textStyle: WidgetStatePropertyAll(
            textTheme.labelLarge?.copyWith(fontWeight: FontWeight.w600)),
      ),
    ),
    outlinedButtonTheme: OutlinedButtonThemeData(
      style: ButtonStyle(
        foregroundColor: WidgetStateProperty.resolveWith((s) =>
            s.contains(WidgetState.disabled) ? p.textTertiary : p.textPrimary),
        backgroundColor: WidgetStateProperty.resolveWith((s) =>
            s.contains(WidgetState.hovered) ? p.fill : Colors.transparent),
        side: WidgetStatePropertyAll(BorderSide(color: p.divider)),
        padding:
            const WidgetStatePropertyAll(EdgeInsets.symmetric(horizontal: 16)),
        minimumSize: const WidgetStatePropertyAll(Size(64, 32)),
        shape: const WidgetStatePropertyAll(pill),
        textStyle: WidgetStatePropertyAll(textTheme.labelMedium),
      ),
    ),
    textButtonTheme: TextButtonThemeData(style: navButton(p.textSecondary)),
    iconButtonTheme: IconButtonThemeData(
      style: ButtonStyle(
        foregroundColor: WidgetStateProperty.resolveWith(
            (s) => s.contains(WidgetState.disabled)
                ? p.textTertiary
                : s.contains(WidgetState.selected)
                    ? p.primary
                    : p.textSecondary),
        iconSize: const WidgetStatePropertyAll(20),
        minimumSize: const WidgetStatePropertyAll(Size(32, 32)),
        padding: const WidgetStatePropertyAll(EdgeInsets.all(6)),
        shape: const WidgetStatePropertyAll(rounded),
      ),
    ),
    popupMenuTheme: PopupMenuThemeData(
      color: p.menu,
      surfaceTintColor: Colors.transparent,
      elevation: 6,
      shadowColor: Colors.black.withValues(
        alpha: scheme.brightness == Brightness.dark ? 0.36 : 0.14,
      ),
      shape: RoundedRectangleBorder(
        borderRadius: const BorderRadius.all(Radius.circular(12)),
        side: BorderSide(color: p.divider.withValues(alpha: 0.7), width: 0.75),
      ),
      textStyle: textTheme.bodyMedium?.copyWith(color: p.textPrimary),
    ),
    dialogTheme: DialogThemeData(
      backgroundColor: p.menu,
      surfaceTintColor: Colors.transparent,
      elevation: 8,
      shape: RoundedRectangleBorder(
        borderRadius: const BorderRadius.all(Radius.circular(14)),
        side: BorderSide(color: p.divider.withValues(alpha: 0.7), width: 0.75),
      ),
      titleTextStyle: textTheme.titleMedium,
      contentTextStyle: textTheme.bodyMedium?.copyWith(color: p.textSecondary),
    ),
    bottomSheetTheme: BottomSheetThemeData(
      backgroundColor: p.menu,
      surfaceTintColor: Colors.transparent,
      showDragHandle: true,
      shape: const RoundedRectangleBorder(
          borderRadius: BorderRadius.vertical(top: Radius.circular(16))),
    ),
    // 标签（发现页的风格、手机上「音乐库」的子分区）：描边的小圆角块，
    // 选中时描边和字变主色、底是主色 8%——网易云的标签就是这个样子。
    chipTheme: ChipThemeData(
      backgroundColor: p.card,
      selectedColor: p.primary.withValues(alpha: 0.08),
      labelStyle: textTheme.labelMedium?.copyWith(color: p.textSecondary),
      secondaryLabelStyle: textTheme.labelMedium?.copyWith(color: p.primary),
      side: BorderSide(color: p.divider),
      shape: const RoundedRectangleBorder(
          borderRadius: BorderRadius.all(Radius.circular(6))),
      showCheckmark: false,
    ),
    tabBarTheme: TabBarThemeData(
      labelColor: p.primary,
      unselectedLabelColor: p.textSecondary,
      labelStyle: textTheme.labelLarge?.copyWith(fontWeight: FontWeight.w600),
      unselectedLabelStyle: textTheme.labelLarge,
      labelPadding: const EdgeInsets.symmetric(horizontal: 14),
      indicatorSize: TabBarIndicatorSize.label,
      dividerColor: p.divider,
      indicator: UnderlineTabIndicator(
        borderRadius: BorderRadius.circular(2),
        insets: const EdgeInsets.fromLTRB(0, 0, 0, 6),
        borderSide: BorderSide(width: 3, color: p.primary),
      ),
      overlayColor: const WidgetStatePropertyAll(Colors.transparent),
    ),
    sliderTheme: SliderThemeData(
      trackHeight: 3,
      activeTrackColor: p.primary,
      inactiveTrackColor: p.divider,
      thumbColor: p.primary,
      activeTickMarkColor: Colors.transparent,
      inactiveTickMarkColor: Colors.transparent,
      thumbShape:
          const RoundSliderThumbShape(enabledThumbRadius: 5, elevation: 1),
      overlayShape: const RoundSliderOverlayShape(overlayRadius: 10),
      trackShape: const RectangularSliderTrackShape(),
    ),
    scrollbarTheme: ScrollbarThemeData(
      thickness: const WidgetStatePropertyAll(6),
      radius: const Radius.circular(3),
      thumbColor: WidgetStateProperty.resolveWith((s) =>
          s.contains(WidgetState.hovered) ||
                  s.contains(WidgetState.dragged) ||
                  s.contains(WidgetState.focused)
              ? p.textSecondary
              : p.textTertiary),
      trackColor: const WidgetStatePropertyAll(Colors.transparent),
      trackBorderColor: const WidgetStatePropertyAll(Colors.transparent),
    ),
    switchTheme: SwitchThemeData(
      thumbColor: WidgetStatePropertyAll(p.card),
      trackColor: WidgetStateProperty.resolveWith(
          (s) => s.contains(WidgetState.selected) ? p.primary : p.divider),
      trackOutlineColor: const WidgetStatePropertyAll(Colors.transparent),
    ),
    tooltipTheme: TooltipThemeData(
      decoration:
          BoxDecoration(color: p.toast, borderRadius: BorderRadius.circular(6)),
      textStyle: textTheme.bodySmall?.copyWith(color: p.onToast),
      waitDuration: const Duration(milliseconds: 400),
    ),
    snackBarTheme: SnackBarThemeData(
      behavior: SnackBarBehavior.floating,
      backgroundColor: p.toast,
      contentTextStyle: textTheme.bodyMedium?.copyWith(color: p.onToast),
      shape: const RoundedRectangleBorder(
          borderRadius: BorderRadius.all(YxRadii.button)),
    ),
  );
}
