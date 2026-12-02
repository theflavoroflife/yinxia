// 自绘标题栏的 Flutter 一半（Windows，design.md §7.1 落地注，2026-12-02）。
// 原生那一半在 windows/runner/window_frame.cpp：客户区铺满整个窗口，顶栏那一条
// 是「拖动窗口」的区域，拖拽 / 双击最大化 / 右键系统菜单 / 贴边分屏都还是
// Windows 自己在做。这边管三件事：
//   · 顶栏上要留给自己点的地方（搜索框、主题 / 设置、窗口按钮）量出位置报给
//     原生（[CaptionRegions] / [ExcludeFromCaption]）；
//   · 右上角的三个窗口按钮（[WindowButtons]）；
//   · 窗口四边换成缩放光标（[ResizeCurtain]；缩放本身是原生做的）。
//
// 「自绘标题栏此刻生效吗」是问原生得来的（[syncWindowFrame] → [DesktopHost.setWindowFrame]）：
// 原生支不支持，而且用户没关。用例里没有原生端，得到 false，于是宽屏用例里
// 不会冒出窗口按钮，现有 finder 都不受影响。
//
// 真窗口上的验收脚本：tool/window_frame_check.ps1（design.md §7.1 落地注）。
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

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

/// 顶栏上「不能拖动窗口」的区域登记处。每个 [ExcludeFromCaption] 量完自己的
/// 位置登记进来；合计变了才往原生发一次。
class CaptionRegions {
  CaptionRegions({required this.send});

  /// 登记合计变了的时候调用，参数是全部区域（逻辑像素，相对 Flutter 视图
  /// 左上角）。
  final void Function(List<Rect> rects) send;

  final _rects = <Object, Rect>{};
  List<Rect> _sent = const [];

  void set(Object owner, Rect? rect) {
    if (rect == null) {
      if (!_rects.containsKey(owner)) return;
      _rects.remove(owner);
    } else {
      if (_rects[owner] == rect) return;
      _rects[owner] = rect;
    }
    _flush();
  }

  /// 全部撤掉（自绘标题栏关掉的时候）。
  void clear() {
    if (_rects.isEmpty && _sent.isEmpty) return;
    _rects.clear();
    _flush();
  }

  void _flush() {
    final rects = _rects.values.toList();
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
  });

  final CaptionRegions regions;
  final Widget child;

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
    return KeyedSubtree(key: _key, child: widget.child);
  }

  void _measure() {
    if (!mounted) return;
    final box = _key.currentContext?.findRenderObject() as RenderBox?;
    if (box == null || !box.hasSize || !box.attached) return;
    widget.regions.set(this, box.localToGlobal(Offset.zero) & box.size);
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
          tooltip: '最小化',
          onPressed: host.minimizeWindow,
          glyph: _Glyph.minimize,
        ),
        _CaptionButton(
          tooltip: maximized ? '还原' : '最大化',
          onPressed: host.toggleMaximizeWindow,
          glyph: maximized ? _Glyph.restore : _Glyph.maximize,
        ),
        _CaptionButton(
          tooltip: '关闭窗口',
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

/// 窗口四边的缩放光标。缩放本身是原生在非客户区做的（顶层的 WM_NCHITTEST），
/// 这里的鼠标事件其实到不了 Flutter——只是鼠标在边上时 WindowFromPoint 找到的
/// 是 Flutter 视图，光标得由这边换。不拦任何事件。
class ResizeCurtain extends StatelessWidget {
  const ResizeCurtain({super.key});

  /// 和原生的 kSideBorder / kTopBorder 一致（逻辑像素）。
  static const _side = 6.0;
  static const _top = 4.0;

  @override
  Widget build(BuildContext context) {
    Widget zone(MouseCursor cursor,
        {double? left,
        double? top,
        double? right,
        double? bottom,
        double? width,
        double? height}) {
      return Positioned(
        left: left,
        top: top,
        right: right,
        bottom: bottom,
        width: width,
        height: height,
        child: MouseRegion(cursor: cursor, child: const SizedBox.expand()),
      );
    }

    // 四角在前：Stack 里靠前的盖住靠后的，角上的斜向光标赢过边上的。
    return Stack(
      children: [
        zone(SystemMouseCursors.resizeUpLeftDownRight,
            left: 0, top: 0, width: _side * 2, height: _side * 2),
        zone(SystemMouseCursors.resizeUpRightDownLeft,
            right: 0, top: 0, width: _side * 2, height: _side * 2),
        zone(SystemMouseCursors.resizeUpRightDownLeft,
            left: 0, bottom: 0, width: _side * 2, height: _side * 2),
        zone(SystemMouseCursors.resizeUpLeftDownRight,
            right: 0, bottom: 0, width: _side * 2, height: _side * 2),
        zone(SystemMouseCursors.resizeLeft,
            left: 0, top: 0, bottom: 0, width: _side),
        zone(SystemMouseCursors.resizeRight,
            right: 0, top: 0, bottom: 0, width: _side),
        zone(SystemMouseCursors.resizeUp,
            left: 0, right: 0, top: 0, height: _top),
        zone(SystemMouseCursors.resizeDown,
            left: 0, right: 0, bottom: 0, height: _side),
      ],
    );
  }
}

/// 按设置问一遍原生：自绘标题栏开还是关。返回「此刻是否生效」——原生端支持
/// 而且用户没关。壳启动时和设置页的开关共用；调用方拿到结果去写
/// [windowFrameProvider]（awaits 之后要先看自己还挂着没有）。
Future<bool> syncWindowFrame(WidgetRef ref) async {
  final wanted = ref.read(appConfigProvider).desktopCustomTitleBar;
  final supported = await ref.read(desktopHostProvider).setWindowFrame(wanted);
  return supported && wanted;
}
