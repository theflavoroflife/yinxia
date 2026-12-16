// 桌面壳的顶栏（§7.1 落地注，2026-12-02）：高 56，左边一个常驻的搜索框
// （搜本地曲库），右边主题切换和设置。网易云的顶栏也是这个路数——搜索框
// 不跟着页面走，人在哪一页都能直接搜。
//
// 自绘标题栏开着的时候（window_frame.dart，Windows）这一条就是窗口的标题栏：
// 搜索框、右边几个按钮都登记成「留给自己点」的区域，其余地方拖动窗口；
// 最右再多出最小化 / 最大化 / 关闭三个窗口按钮。
//
// 搜索框只是个壳：文字交给壳（app_shell.dart）去写 trackQueryProvider，
// 歌曲页在宽屏下不再画自己的搜索框（窄屏没有顶栏，还在页面里）。
import 'package:flutter/services.dart' show LogicalKeyboardKey;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../config/app_config.dart';
import '../../config/providers.dart' show localeModeProvider, themeModeProvider;
import 'package:yinxia/l10n/yx_l10n.dart';
import '../theme/theme.dart';
import '../web/web_cloud_controls.dart';
import 'section.dart';
import 'window_frame.dart';

/// 顶栏搜索框的焦点（宽屏 Ctrl+F）。和 `searchFocusProvider` 分开：那个
/// 挂在页面自己的搜索框上（发现页、窄屏的歌曲页），一个 FocusNode 同时
/// 只能挂一个 TextField。
final topBarSearchFocusProvider = Provider<FocusNode>((ref) {
  final node = FocusNode(skipTraversal: true);
  ref.onDispose(node.dispose);
  return node;
});

class YxTopBar extends ConsumerWidget {
  const YxTopBar({
    super.key,
    required this.searchController,
    required this.onSearchChanged,
    required this.onSettings,
    required this.captionRegions,
  });

  final TextEditingController searchController;
  final ValueChanged<String> onSearchChanged;

  /// 点设置按钮。为 null 时不出这个按钮（网页上没有设置页，design.md §23.4）。
  final VoidCallback? onSettings;

  /// 自绘标题栏用：顶栏上哪些地方要留给自己点（见 window_frame.dart）。
  final CaptionRegions captionRegions;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final frame = ref.watch(windowFrameProvider);
    return SizedBox(
      height: YxShell.topBarHeight,
      child: Padding(
        // 自绘标题栏开着时窗口按钮要贴到窗口的右上角，右边不留白。
        padding: EdgeInsets.only(left: 20, right: frame ? 0 : 20),
        child: Row(
          children: [
            ExcludeFromCaption(
              regions: captionRegions,
              child: _SearchField(
                controller: searchController,
                focusNode: ref.watch(topBarSearchFocusProvider),
                onChanged: onSearchChanged,
              ),
            ),
            const Spacer(),
            ExcludeFromCaption(
              regions: captionRegions,
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const WebCloudTopBarControls(),
                  const _LanguageMenu(),
                  const _ThemeMenu(),
                  if (onSettings != null)
                    IconButton(
                      tooltip: context.tr('设置'),
                      icon: const Icon(Icons.settings_outlined),
                      onPressed: onSettings,
                    ),
                ],
              ),
            ),
            if (frame) ...[
              const SizedBox(width: 8),
              ExcludeFromCaption(
                regions: captionRegions,
                child: const WindowButtons(),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

class _SearchField extends StatefulWidget {
  const _SearchField({
    required this.controller,
    required this.focusNode,
    required this.onChanged,
  });

  final TextEditingController controller;
  final FocusNode focusNode;
  final ValueChanged<String> onChanged;

  @override
  State<_SearchField> createState() => _SearchFieldState();
}

class _SearchFieldState extends State<_SearchField> {
  @override
  void initState() {
    super.initState();
    // 有字的时候才出「清空」按钮：跟着 controller 重建。
    widget.controller.addListener(_onText);
  }

  @override
  void dispose() {
    widget.controller.removeListener(_onText);
    super.dispose();
  }

  void _onText() => setState(() {});

  void _clear() {
    widget.controller.clear();
    widget.onChanged('');
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return SizedBox(
      width: 320,
      child: CallbackShortcuts(
        // Esc（§7.5）清空搜索：焦点在这个框里时按键最先到这里。
        bindings: {
          const SingleActivator(LogicalKeyboardKey.escape): _clear,
        },
        child: TextField(
          controller: widget.controller,
          focusNode: widget.focusNode,
          onChanged: widget.onChanged,
          style: theme.textTheme.bodyMedium,
          textInputAction: TextInputAction.search,
          decoration: InputDecoration(
            prefixIcon: const Icon(Icons.search, size: 18),
            // 默认的前缀图标占 48 高，框会被撑成一方块；收到 36，整框 36。
            prefixIconConstraints:
                const BoxConstraints.tightFor(width: 40, height: 36),
            hintText: context.tr('搜索音乐库'),
            // 药丸形（网易云的搜索框），比通用的 8 圆角更圆。
            border: const OutlineInputBorder(
              borderRadius: BorderRadius.all(Radius.circular(18)),
              borderSide: BorderSide.none,
            ),
            contentPadding: const EdgeInsets.symmetric(vertical: 9),
            suffixIcon: widget.controller.text.isEmpty
                ? null
                : IconButton(
                    tooltip: context.tr('清空'),
                    iconSize: 16,
                    padding: EdgeInsets.zero,
                    constraints:
                        const BoxConstraints.tightFor(width: 28, height: 28),
                    icon: const Icon(Icons.close),
                    onPressed: _clear,
                  ),
            suffixIconConstraints:
                const BoxConstraints.tightFor(width: 32, height: 36),
          ),
        ),
      ),
    );
  }
}

/// 主题：深 / 浅 / 跟随系统。图标是当前那一种，点开三选一；和设置页
/// 「外观」写的是同一个 config.theme。
class _ThemeMenu extends ConsumerWidget {
  const _ThemeMenu();

  static const _icon = {
    AppThemeMode.dark: Icons.dark_mode_outlined,
    AppThemeMode.light: Icons.light_mode_outlined,
    AppThemeMode.system: Icons.brightness_auto_outlined,
  };

  static String _modeLabel(BuildContext context, AppThemeMode mode) =>
      switch (mode) {
        AppThemeMode.dark => context.tr('深色'),
        AppThemeMode.light => context.tr('浅色'),
        AppThemeMode.system => context.tr('跟随系统'),
      };

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final mode = ref.watch(themeModeProvider);
    return PopupMenuButton<AppThemeMode>(
      tooltip: context.tr('主题'),
      icon: Icon(_icon[mode]),
      onSelected: (m) => applyThemeMode(ref, m),
      itemBuilder: (context) => [
        for (final m in AppThemeMode.values)
          CheckedPopupMenuItem(
            value: m,
            checked: m == mode,
            child: Text(_modeLabel(context, m)),
          ),
      ],
    );
  }
}

/// 顶栏快捷语言切换：跟随系统 / 简体中文 / 繁體中文 / English / 日本語 / 한국어。
class _LanguageMenu extends ConsumerWidget {
  const _LanguageMenu();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final mode = ref.watch(localeModeProvider);
    return PopupMenuButton<AppLocaleMode>(
      tooltip: context.tr('语言'),
      icon: const Icon(Icons.language_outlined),
      onSelected: (m) => applyLocaleMode(ref, m),
      itemBuilder: (context) => [
        for (final m in AppLocaleMode.values)
          CheckedPopupMenuItem(
            value: m,
            checked: m == mode,
            child: Text(YxL10n.modeLabel(m, context)),
          ),
      ],
    );
  }
}
