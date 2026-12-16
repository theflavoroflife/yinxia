// App 的根：MaterialApp、深浅两套主题、顶栏那一条的让位、手机上的状态栏样式，
// 以及启动失败时的错误页（design.md §7、§7.4）。桌面 / 手机 / iOS 的入口
// （main.dart）和网页入口（design.md §23）共用这一份——所以这里不 import
// dart:io、dart:ffi 和 media_kit，启动期要做的事（核心、下载配置、扫描、同步）
// 都留在各个入口里。
import 'package:flutter/services.dart' show SystemUiOverlayStyle;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../config/app_config.dart' show AppThemeMode;
import '../config/providers.dart' show localeModeProvider, themeModeProvider;
import 'package:yinxia/l10n/yx_l10n.dart';
import 'app_shell.dart';
import 'shell/window_frame.dart' show CaptionStripGuard, RouteDepthObserver;
import 'theme/theme.dart';

class YinxiaApp extends ConsumerWidget {
  const YinxiaApp({super.key, this.startupError, this.navigatorKey});

  /// 入口里那次 `CoreClient.init` 失败的原因。null = 一切正常。
  final Object? startupError;

  /// 可选：静态网页云端模式传入，供按需播放触发登录弹窗时取当前上下文。
  final GlobalKey<NavigatorState>? navigatorKey;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    // 深浅两套都给，跟 themeMode 走（§8.2 theme，设置页「外观」切换时这里重建）。
    final mode = ref.watch(themeModeProvider);
    final localeMode = ref.watch(localeModeProvider);
    return MaterialApp(
      navigatorKey: navigatorKey,
      onGenerateTitle: (context) => context.tr('音匣'),
      locale: YxL10n.toFlutterLocale(localeMode),
      supportedLocales: YxL10n.supportedLocales,
      localeResolutionCallback: YxL10n.resolveSystemLocale,
      localizationsDelegates: const [
        YxL10n.delegate,
        ...GlobalMaterialLocalizations.delegates,
      ],
      theme: buildYxLightTheme(),
      darkTheme: buildYxDarkTheme(),
      // 顶栏那一条：上面盖着别的页面时整条让给那一页（design.md §7.1 落地注）。
      navigatorObservers: [RouteDepthObserver(ref)],
      builder: (context, child) => CaptionStripGuard(
        // 手机上的状态栏（时钟 / 电量）跟着主题走（design.md §7.3 落地注
        // 「缺省浅色」）。壳的顶部没有 AppBar，没人替它告诉系统图标该是深
        // 还是浅——浅色界面配系统缺省的白色图标就看不见了。带 AppBar 的
        // 页面自己那一层盖在它上面，优先。
        child: AnnotatedRegion<SystemUiOverlayStyle>(
          value: _statusBarStyle(context),
          child: child!,
        ),
      ),
      themeMode: switch (mode) {
        AppThemeMode.dark => ThemeMode.dark,
        AppThemeMode.light => ThemeMode.light,
        AppThemeMode.system => ThemeMode.system,
      },
      home: startupError == null
          ? const AppShell()
          : _StartupErrorView(error: startupError!),
    );
  }
}

/// 整个 App 兜底的状态栏样式：底色取主题的窗口底色，图标的明暗跟主题
/// （Android 看 `statusBarIconBrightness`，iOS 看 `statusBarBrightness`，
/// 两边的意思正好相反）。只动状态栏，导航栏保持系统的样子。Android 15 起
/// 底色不再生效（状态栏透明，由 App 画到它底下），图标的明暗仍然管用；
/// 桌面端没有状态栏，这一层不起作用。
SystemUiOverlayStyle _statusBarStyle(BuildContext context) {
  final dark = Theme.of(context).brightness == Brightness.dark;
  return SystemUiOverlayStyle(
    statusBarColor: YxColors.of(context).background,
    statusBarIconBrightness: dark ? Brightness.light : Brightness.dark,
    statusBarBrightness: dark ? Brightness.dark : Brightness.light,
  );
}

/// 启动期失败的展示。库找不到 / ABI 对不上这类错误用户看不懂，但把原始
/// 错误带出去（截图发回来）有用；重试需要重启进程，界面给不了。
class _StartupErrorView extends StatelessWidget {
  const _StartupErrorView({required this.error});

  final Object error;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Scaffold(
      appBar: AppBar(title: Text(context.tr('音匣'))),
      body: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 520),
          child: Card(
            color: theme.colorScheme.errorContainer,
            child: Padding(
              padding: const EdgeInsets.all(24),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(Icons.error_outline,
                      size: 48, color: theme.colorScheme.error),
                  const SizedBox(height: 16),
                  Text(context.tr('核心没起来'), style: theme.textTheme.titleMedium),
                  const SizedBox(height: 8),
                  Text('$error', style: theme.textTheme.bodySmall),
                  const SizedBox(height: 16),
                  Text(
                    context.tr('重启 App 会再试一次；持续失败的话把这个错误截图发回来。'),
                    style: theme.textTheme.bodySmall
                        ?.copyWith(color: theme.colorScheme.onSurfaceVariant),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}
