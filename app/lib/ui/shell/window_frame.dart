// 自绘标题栏的 Flutter 一半（Windows，design.md §7.1 落地注，2026-12-02）。
// 原生那一半在 windows/runner/window_frame.cpp：客户区铺满整个窗口，顶栏那一条
// 是「拖动窗口」的区域，拖拽 / 双击最大化 / 右键系统菜单 / 贴边分屏都还是
// Windows 自己在做（光标也由 Windows 换）。这边管两件事：
//   · 顶栏上要留给自己点的地方（搜索框、主题 / 设置、窗口按钮）量出位置报给
//     原生（[CaptionRegions] / [ExcludeFromCaption]）；
//   · 右上角的三个窗口按钮（[WindowButtons]）。
//
// 「自绘标题栏此刻生效吗」是问原生得来的（[syncWindowFrame] → [DesktopHost.setWindowFrame]）：
// 原生支不支持，而且用户没关。用例里没有原生端，得到 false，于是宽屏用例里
// 不会冒出窗口按钮，现有 finder 都不受影响。
//
// 真窗口上的验收脚本：tool/window_frame_check.ps1（design.md §7.1 落地注）。
import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:yinxia/l10n/yx_l10n.dart';

import '../../config/providers.dart' show appConfigProvider;
import '../../platform/desktop_host.dart';
import '../theme/theme.dart';

/// 自绘标题栏此刻是否生效（原生端支持，而且用户没关）。
///
/// 初值直接取设置里的值：开着的话三个窗口按钮从第一帧就在，启动后顶栏右边
/// 不会再跳一下。原生要是不支持（别的平台），[syncWindowFrame] 会改成 false。
final windowFrameProvider = StateProvider<bool>(
    (ref) => ref.watch(appConfigProvider).desktopCustomTitleBar);

/// 窗口此刻是不是最大化（决定中间那个按钮画「最大化」还是「还原」）。
final windowMaximizedProvider = StateProvider<bool>((ref) => false);

const playerCaptionRouteName = '/player';
const aggregatorCaptionRouteName = '/aggregator';
const qqDownloadCaptionRouteName = '/qq-download';

enum CaptionScope { shell, player, aggregator, qqDownload, overlay }

/// 顶栏上「不能拖动窗口」的区域登记处。每个 [ExcludeFromCaption] 量完自己的
/// 位置登记进来；合计变了才往原生发一次。
class CaptionRegions {
  CaptionRegions({required this.send});

  /// 登记合计变了的时候调用，参数是全部区域（逻辑像素，相对 Flutter 视图
  /// 左上角）。
  final void Function(List<Rect> rects) send;

  final _rects = <Object, ({Rect rect, CaptionScope scope})>{};
  List<Rect> _sent = const [];
  CaptionScope _active = CaptionScope.shell;

  void set(Object owner, Rect? rect,
      {CaptionScope scope = CaptionScope.shell}) {
    if (rect == null) {
      if (!_rects.containsKey(owner)) return;
      _rects.remove(owner);
    } else {
      final region = (rect: rect, scope: scope);
      if (_rects[owner] == region) return;
      _rects[owner] = region;
    }
    _flush();
  }

  void activate(CaptionScope scope) {
    if (_active == scope) return;
    _active = scope;
    _flush();
  }

  /// 全部撤掉（自绘标题栏关掉的时候）。
  void clear() {
    if (_rects.isEmpty && _sent.isEmpty) return;
    _rects.clear();
    _flush();
  }

  void _flush() {
    final rects = [
      for (final region in _rects.values)
        if (region.scope == _active || region.scope == CaptionScope.overlay)
          region.rect,
    ];
    var same = rects.length == _sent.length;
    for (var i = 0; same && i < rects.length; i++) {
      same = rects[i] == _sent[i];
    }
    if (same) return;
    _sent = rects;
    send(rects);
  }
}

/// 把一个控件从「拖动窗口」的区域里挖出来：它量完自己的位置报给
/// [CaptionRegions]，鼠标在它上面就是普通的点击。
class ExcludeFromCaption extends StatefulWidget {
  const ExcludeFromCaption({
    super.key,
    required this.regions,
    required this.child,
    this.scope = CaptionScope.shell,
  });

  final CaptionRegions regions;
  final Widget child;
  final CaptionScope scope;

  @override
  State<ExcludeFromCaption> createState() => _ExcludeFromCaptionState();
}

class _ExcludeFromCaptionState extends State<ExcludeFromCaption> {
  final _key = GlobalKey();

  @override
  void dispose() {
    widget.regions.set(this, null);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    // 位置要等这一帧排完才知道；窗口拖到别的 DPI 的屏幕上、改字号都会
    // 重新走一遍 build，所以每次 build 都重量一次（合计没变就不发）。
    WidgetsBinding.instance.addPostFrameCallback((_) => _measure());
    return NotificationListener<SizeChangedLayoutNotification>(
      onNotification: (_) {
        WidgetsBinding.instance.addPostFrameCallback((_) => _measure());
        return false;
      },
      child: SizeChangedLayoutNotifier(key: _key, child: widget.child),
    );
  }

  void _measure() {
    if (!mounted) return;
    final box = _key.currentContext?.findRenderObject() as RenderBox?;
    if (box == null || !box.hasSize || !box.attached) return;
    widget.regions.set(this, box.localToGlobal(Offset.zero) & box.size,
        scope: widget.scope);
  }
}

/// 自绘标题栏的三个窗口按钮（右上角）：最小化 / 最大化（还原）/ 关闭。
/// 46 宽、和顶栏等高，平时透明，移上去浮一层底色；「关闭」移上去是 Windows
/// 标题栏那个红（`#E81123`）配白图标。图标是自己画的细线，不用 Material 的
/// 字体图标——那些在别的测试里被当 finder 用着（行尾的 ✕ 就是 `Icons.close`）。
class WindowButtons extends ConsumerWidget {
  const WindowButtons({super.key});

  /// 一个按钮的宽度。
  static const buttonWidth = 46.0;

  /// Windows 10 标题栏「关闭」按钮悬停 / 按下的底色。
  static const closeHover = Color(0xFFE81123);
  static const closePressed = Color(0xFFF1707A);

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final host = ref.read(desktopHostProvider);
    final maximized = ref.watch(windowMaximizedProvider);
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        _CaptionButton(
          tooltip: context.tr('最小化'),
          onPressed: host.minimizeWindow,
          glyph: _Glyph.minimize,
        ),
        _CaptionButton(
          tooltip: maximized ? context.tr('还原') : context.tr('最大化'),
          onPressed: host.toggleMaximizeWindow,
          glyph: maximized ? _Glyph.restore : _Glyph.maximize,
        ),
        _CaptionButton(
          tooltip: context.tr('关闭窗口'),
          close: true,
          onPressed: host.closeWindow,
          glyph: _Glyph.close,
        ),
      ],
    );
  }
}

enum _Glyph { minimize, maximize, restore, close }

class _CaptionButton extends StatefulWidget {
  const _CaptionButton({
    required this.tooltip,
    required this.onPressed,
    required this.glyph,
    this.close = false,
  });

  final String tooltip;
  final VoidCallback onPressed;
  final _Glyph glyph;

  /// 「关闭」：悬停 / 按下时用 Windows 标题栏那套红底白图标。
  final bool close;

  @override
  State<_CaptionButton> createState() => _CaptionButtonState();
}

class _CaptionButtonState extends State<_CaptionButton> {
  bool _hover = false;
  bool _down = false;

  @override
  Widget build(BuildContext context) {
    final colors = YxColors.of(context);
    final bool active = _hover || _down;
    final Color background;
    final Color foreground;
    if (widget.close) {
      background = _down
          ? WindowButtons.closePressed
          : _hover
              ? WindowButtons.closeHover
              : Colors.transparent;
      foreground = active ? Colors.white : colors.textPrimary;
    } else {
      background = active
          ? colors.textPrimary.withValues(alpha: _down ? 0.10 : 0.06)
          : Colors.transparent;
      foreground = colors.textPrimary;
    }
    final backgroundForGlyph = background.a == 0 ? colors.card : background;

    return Tooltip(
      message: widget.tooltip,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTapDown: (_) => setState(() => _down = true),
        onTapCancel: () => setState(() => _down = false),
        onTapUp: (_) => setState(() => _down = false),
        onTap: widget.onPressed,
        child: MouseRegion(
          onEnter: (_) => setState(() => _hover = true),
          onExit: (_) => setState(() {
            _hover = false;
            _down = false;
          }),
          child: SizedBox(
            width: WindowButtons.buttonWidth,
            height: YxShell.topBarHeight,
            child: DecoratedBox(
              decoration: BoxDecoration(color: background),
              child: Center(
                child: CustomPaint(
                  size: const Size.square(10),
                  painter: _GlyphPainter(
                    widget.glyph,
                    color: foreground,
                    background: backgroundForGlyph,
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// 10px 见方的细线图标，照 Windows 10 标题栏按钮的样子画：一条横线 / 一个方框 /
/// 两个错开的方框 / 一个叉。
class _GlyphPainter extends CustomPainter {
  const _GlyphPainter(this.glyph,
      {required this.color, required this.background});

  final _Glyph glyph;
  final Color color;

  /// 「还原」图标里两个方框错开，前面那个要用底色把交叠处盖掉。
  final Color background;

  @override
  void paint(Canvas canvas, Size size) {
    final left = (size.width - 10) / 2;
    final top = (size.height - 10) / 2;
    final stroke = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1;
    final fill = Paint()..color = background;
    switch (glyph) {
      case _Glyph.minimize:
        canvas.drawLine(
            Offset(left, top + 5.5), Offset(left + 10, top + 5.5), stroke);
      case _Glyph.maximize:
        canvas.drawRect(Rect.fromLTWH(left + 0.5, top + 0.5, 9, 9), stroke);
      case _Glyph.restore:
        canvas.drawRect(Rect.fromLTWH(left + 2.5, top + 0.5, 7, 7), stroke);
        canvas.drawRect(Rect.fromLTWH(left + 0.5, top + 2.5, 7, 7), fill);
        canvas.drawRect(Rect.fromLTWH(left + 0.5, top + 2.5, 7, 7), stroke);
      case _Glyph.close:
        canvas.drawLine(Offset(left, top), Offset(left + 10, top + 10), stroke);
        canvas.drawLine(Offset(left + 10, top), Offset(left, top + 10), stroke);
    }
  }

  @override
  bool shouldRepaint(_GlyphPainter old) =>
      old.glyph != glyph || old.color != color || old.background != background;
}

/// 按设置问一遍原生：自绘标题栏开还是关。返回「此刻是否生效」——原生端支持
/// 而且用户没关。壳启动时和设置页的开关共用；调用方拿到结果去写
/// [windowFrameProvider]（awaits 之后要先看自己还挂着没有）。
Future<bool> syncWindowFrame(WidgetRef ref) async {
  final wanted = ref.read(appConfigProvider).desktopCustomTitleBar;
  final supported = await ref.read(desktopHostProvider).setWindowFrame(wanted);
  return supported && wanted;
}

/// 顶栏上「不能拖动窗口」的区域登记处，整个 App 一份。登记一变就报给原生
/// （高度就是顶栏那一条的高度）。
final captionRegionsProvider = Provider<CaptionRegions>((ref) {
  final host = ref.read(desktopHostProvider);
  return CaptionRegions(
    send: (rects) => unawaited(host.setCaptionRegions(
        height: YxShell.topBarHeight, exclusions: rects)),
  );
});

/// 根导航器上比首页多压了几层路由：播放页、专辑 / 歌单详情、对话框、弹出菜单
/// 都算。由 [RouteDepthObserver] 维护，给 [CaptionStripGuard] 用。
final routeDepthProvider = StateProvider<int>((ref) => 0);
final _activeCaptionScopeProvider =
    StateProvider<CaptionScope>((ref) => CaptionScope.shell);

/// 挂在 `MaterialApp.navigatorObservers` 上，数根导航器上压了几层路由。
class RouteDepthObserver extends NavigatorObserver {
  RouteDepthObserver(this.ref);

  final WidgetRef ref;

  void _bump(int delta) {
    final depth = ref.read(routeDepthProvider.notifier);
    depth.state = (depth.state + delta).clamp(0, 1000);
  }

  @override
  void didChangeTop(Route<dynamic> topRoute, Route<dynamic>? previousTopRoute) {
    final scope = switch (topRoute.settings.name) {
      playerCaptionRouteName => CaptionScope.player,
      aggregatorCaptionRouteName => CaptionScope.aggregator,
      qqDownloadCaptionRouteName => CaptionScope.qqDownload,
      _ => CaptionScope.shell,
    };
    final active = ref.read(_activeCaptionScopeProvider.notifier);
    if (active.state == scope) return;
    active.state = scope;
    ref.read(captionRegionsProvider).activate(scope);
  }

  @override
  void didPush(Route<dynamic> route, Route<dynamic>? previousRoute) {
    // App 刚启动时把首页推上来那一次没有「前一个」，不算。
    if (previousRoute != null) _bump(1);
  }

  @override
  void didPop(Route<dynamic> route, Route<dynamic>? previousRoute) {
    if (previousRoute != null) _bump(-1);
  }

  @override
  void didRemove(Route<dynamic> route, Route<dynamic>? previousRoute) {
    if (previousRoute != null) _bump(-1);
  }
}

/// 上面盖着别的页面时，把顶栏那一条整条登记成「留给自己点」。
///
/// 专辑等详情页、弹窗和菜单的控件需要整条顶栏可点。播放页登记了自己的
/// 按钮，只在它位于最上层时把标题和空白留给拖动。弹窗关闭后恢复播放页规则。
class CaptionStripGuard extends ConsumerWidget {
  const CaptionStripGuard({super.key, required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    // 只在真的盖着东西时才去读 windowFrameProvider：它要读配置，而启动失败的
    // 错误页是没有配置可读的。
    final covered = ref.watch(routeDepthProvider) > 0;
    final activeScope = ref.watch(_activeCaptionScopeProvider);
    final frame = covered &&
        activeScope == CaptionScope.shell &&
        ref.watch(windowFrameProvider);
    return Stack(
      children: [
        child,
        if (frame)
          Positioned(
            top: 0,
            left: 0,
            right: 0,
            height: YxShell.topBarHeight,
            child: ExcludeFromCaption(
              regions: ref.watch(captionRegionsProvider),
              scope: CaptionScope.overlay,
              child: const IgnorePointer(child: SizedBox.expand()),
            ),
          ),
      ],
    );
  }
}
