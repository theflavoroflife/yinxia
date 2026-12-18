// 精细播放进度条（design.md §7.1 / §7.3）：
//   · 取代 Material 默认笨重的 Slider 外观（左右 24px 多余留白、已播/未播轨道
//     不等高、48px 过高占位、拖动时每帧触发后端 seek 造成抖动）；
//   · 轨道两端严格与父容器左右对齐，便于和下方/两侧的时间文字像素级齐平；
//   · 悬停或拖动时轨道平滑加粗（2.5→4.5px / 3→4.5px）、手柄柔光放大；
//   · 拖动期间本地 60fps 预览进度并通过 [onScrubbingChanged] 同步更新外部时间，
//     松手（onChangeEnd）再提交一次 [onSeek]，避免云端流媒体拖动卡顿；
//   · 内部仍使用 Flutter 原生 [Slider] 并包裹 [IsolatedSemantics]（§15.8），
//     完整保留无障碍语义、键盘方向键微调与现有测试兼容性。
import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';

import '../common/isolated_semantics.dart';
import '../theme/theme.dart';

/// 进度条配色风格：
///   · [brand] 桌面与浅/深主题通用（网易云品牌红渐变轨道 + 白芯红圈手柄）；
///   · [atmosphere] 移动沉浸式暗红黑胶背景（柔白渐变轨道 + 纯白柔光手柄）。
enum YxProgressStyle { brand, atmosphere }

/// 精细播放进度条，带悬停/拖动微动效、本地无抖动拖拽预览与可选悬浮时间气泡。
class YxProgressSlider extends StatefulWidget {
  const YxProgressSlider({
    super.key,
    required this.positionMs,
    required this.durationMs,
    this.onSeek,
    this.onScrubbingChanged,
    this.style = YxProgressStyle.brand,
    this.showThumbAtRest = true,
    this.showDragTooltip = false,
    this.height = 28,
    this.restingTrackHeight = 2.5,
    this.activeTrackHeight = 4.5,
    this.restingThumbRadius = 4.5,
    this.activeThumbRadius = 7.0,
    this.horizontalInset = 0,
  });

  /// 当前播放位置（毫秒）。
  final int positionMs;

  /// 总时长（毫秒）；<= 0 时禁用拖动。
  final int durationMs;

  /// 松手（或键盘/读屏步进）时提交最终跳转位置（毫秒）。
  final ValueChanged<int>? onSeek;

  /// 拖动中的实时预览毫秒数；松手或取消时回调 `null`。
  final ValueChanged<int?>? onScrubbingChanged;

  final YxProgressStyle style;

  /// 静息状态下是否常显小圆点手柄（桌面底栏设 false，悬停/拖动时优雅浮现）。
  final bool showThumbAtRest;

  /// 拖动时是否在手柄上方浮现时间气泡（移动端沉浸播放页开启）。
  final bool showDragTooltip;

  /// 触控/点击热区高度。
  final double height;
  final double restingTrackHeight;
  final double activeTrackHeight;
  final double restingThumbRadius;
  final double activeThumbRadius;

  /// 轨道相对左右边界的内缩；0 时与下方时间戳严格齐平。
  final double horizontalInset;

  @override
  State<YxProgressSlider> createState() => _YxProgressSliderState();
}

class _YxProgressSliderState extends State<YxProgressSlider> {
  bool _hovered = false;
  bool _dragging = false;
  double? _draggingMs;

  @override
  void didUpdateWidget(covariant YxProgressSlider oldWidget) {
    super.didUpdateWidget(oldWidget);
    // 曲目重置或时长失效时退出拖拽态，避免残留旧歌曲的拖拽值。
    if (widget.durationMs <= 0 && (_dragging || _draggingMs != null)) {
      _dragging = false;
      _draggingMs = null;
    }
  }

  void _handleStart(double value) {
    setState(() {
      _dragging = true;
      _draggingMs = value;
    });
    widget.onScrubbingChanged?.call(value.round());
  }

  void _handleChanged(double value) {
    if (_dragging) {
      setState(() => _draggingMs = value);
      widget.onScrubbingChanged?.call(value.round());
    } else {
      // 键盘方向键或无障碍增减不经过 onChangeStart/onChangeEnd，直接提交。
      widget.onSeek?.call(value.round());
    }
  }

  void _handleEnd(double value) {
    setState(() {
      _dragging = false;
      _draggingMs = null;
    });
    widget.onScrubbingChanged?.call(null);
    widget.onSeek?.call(value.round());
  }

  @override
  Widget build(BuildContext context) {
    final enabled = widget.durationMs > 0 && widget.onSeek != null;
    final maxMs = widget.durationMs > 0 ? widget.durationMs.toDouble() : 1.0;
    final displayMs =
        (_draggingMs ?? widget.positionMs.toDouble()).clamp(0.0, maxMs);
    final fraction = maxMs > 0 ? (displayMs / maxMs).clamp(0.0, 1.0) : 0.0;

    final colors = YxColors.of(context);
    final isAtmosphere = widget.style == YxProgressStyle.atmosphere;
    final activeGradient = isAtmosphere
        ? const LinearGradient(
            colors: [
              YxPlayerAtmosphere.sliderActiveStart,
              YxPlayerAtmosphere.sliderActive,
            ],
          )
        : LinearGradient(
            colors: [colors.primary, colors.primaryGradientEnd],
          );
    final inactiveColor =
        isAtmosphere ? YxPlayerAtmosphere.sliderInactive : colors.divider;
    final thumbFill =
        isAtmosphere ? YxPlayerAtmosphere.sliderThumb : colors.onPrimary;
    final thumbRing = isAtmosphere ? null : colors.primary;
    final haloColor = isAtmosphere
        ? YxPlayerAtmosphere.sliderThumbGlow
        : colors.primary.withValues(alpha: 0.24);
    final shadowColor = isAtmosphere
        ? YxPlayerAtmosphere.sliderThumbShadow
        : Colors.black.withValues(alpha: 0.22);
    final trackGlow = isAtmosphere
        ? YxPlayerAtmosphere.sliderThumbGlow
        : colors.primary.withValues(alpha: 0.30);

    final emphasized = enabled && (_hovered || _dragging);
    final targetEmphasis = emphasized ? 1.0 : 0.0;
    final reduceMotion = MediaQuery.disableAnimationsOf(context);

    return MouseRegion(
      cursor: enabled ? SystemMouseCursors.click : SystemMouseCursors.basic,
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() => _hovered = false),
      child: TweenAnimationBuilder<double>(
        tween: Tween<double>(end: targetEmphasis),
        duration:
            reduceMotion ? Duration.zero : const Duration(milliseconds: 140),
        curve: Curves.easeOutCubic,
        builder: (context, t, _) {
          final trackHeight = lerpDouble(
            widget.restingTrackHeight,
            widget.activeTrackHeight,
            t,
          );
          final restRadius =
              widget.showThumbAtRest ? widget.restingThumbRadius : 0.0;
          final thumbRadius = enabled
              ? lerpDouble(restRadius, widget.activeThumbRadius, t)
              : 0.0;
          final haloRadius =
              thumbRadius > 0 ? thumbRadius + lerpDouble(0.0, 5.5, t) : 0.0;

          final slider = SizedBox(
            height: widget.height,
            child: SliderTheme(
              data: SliderTheme.of(context).copyWith(
                trackHeight: trackHeight,
                activeTrackColor: isAtmosphere
                    ? YxPlayerAtmosphere.sliderActive
                    : colors.primary,
                inactiveTrackColor: inactiveColor,
                disabledActiveTrackColor: inactiveColor,
                disabledInactiveTrackColor: inactiveColor,
                thumbColor: thumbFill,
                overlayColor: Colors.transparent,
                overlayShape: SliderComponentShape.noOverlay,
                tickMarkShape: SliderTickMarkShape.noTickMark,
                trackShape: YxPillSliderTrackShape(
                  horizontalInset: widget.horizontalInset,
                  activeGradient: activeGradient,
                  glowColor: _dragging ? trackGlow : null,
                  glowSigma: _dragging ? 4.0 : 0.0,
                ),
                thumbShape: YxGlowThumbShape(
                  radius: thumbRadius,
                  haloRadius: haloRadius,
                  fillColor: thumbFill,
                  ringColor: thumbRing,
                  ringWidth: thumbRing != null ? 1.8 : 0.0,
                  haloColor: haloColor.withValues(alpha: haloColor.a * t),
                  shadowColor: shadowColor,
                ),
              ),
              child: IsolatedSemantics(
                child: Slider(
                  value: displayMs,
                  min: 0,
                  max: maxMs,
                  padding: EdgeInsets.zero,
                  semanticFormatterCallback: (v) => formatTrackTime(v.round()),
                  onChangeStart: enabled ? _handleStart : null,
                  onChanged: enabled ? _handleChanged : null,
                  onChangeEnd: enabled ? _handleEnd : null,
                ),
              ),
            ),
          );

          if (!widget.showDragTooltip) return slider;

          return Stack(
            clipBehavior: Clip.none,
            children: [
              slider,
              if (_dragging)
                Positioned.fill(
                  child: IgnorePointer(
                    child: LayoutBuilder(
                      builder: (context, constraints) {
                        final trackWidth = math.max(
                          0.0,
                          constraints.maxWidth - widget.horizontalInset * 2,
                        );
                        const pillBoxWidth = 76.0;
                        final rawCenter =
                            widget.horizontalInset + trackWidth * fraction;
                        final left = (rawCenter - pillBoxWidth / 2)
                            .clamp(
                              0.0,
                              math.max(
                                  0.0, constraints.maxWidth - pillBoxWidth),
                            )
                            .toDouble();
                        return Stack(
                          clipBehavior: Clip.none,
                          children: [
                            Positioned(
                              top: -34,
                              left: left,
                              width: pillBoxWidth,
                              child: Center(
                                child: DecoratedBox(
                                  decoration: BoxDecoration(
                                    color: isAtmosphere
                                        ? YxPlayerAtmosphere.scrubBadgeBg
                                        : colors.toast,
                                    borderRadius: BorderRadius.circular(12),
                                    border: Border.all(
                                      color: isAtmosphere
                                          ? YxPlayerAtmosphere.scrubBadgeBorder
                                          : colors.divider,
                                      width: 0.8,
                                    ),
                                  ),
                                  child: Padding(
                                    padding: const EdgeInsets.symmetric(
                                        horizontal: 9, vertical: 3),
                                    child: Text(
                                      formatTrackTime(displayMs.round()),
                                      maxLines: 1,
                                      softWrap: false,
                                      style: TextStyle(
                                        fontSize: 11,
                                        fontWeight: FontWeight.w500,
                                        color: isAtmosphere
                                            ? YxPlayerAtmosphere.textPrimary
                                            : colors.onToast,
                                        fontFeatures: const [
                                          FontFeature.tabularFigures(),
                                        ],
                                      ),
                                    ),
                                  ),
                                ),
                              ),
                            ),
                          ],
                        );
                      },
                    ),
                  ),
                ),
            ],
          );
        },
      ),
    );
  }
}

/// 等高胶囊进度轨道：去掉 Material 默许的「已播比未播粗 2px」台阶，
/// 支持水平渐变填充与拖拽时的柔和发光。
class YxPillSliderTrackShape extends SliderTrackShape {
  const YxPillSliderTrackShape({
    this.horizontalInset = 0,
    this.activeGradient,
    this.glowColor,
    this.glowSigma = 0,
  });

  final double horizontalInset;
  final Gradient? activeGradient;
  final Color? glowColor;
  final double glowSigma;

  @override
  Rect getPreferredRect({
    required RenderBox parentBox,
    Offset offset = Offset.zero,
    required SliderThemeData sliderTheme,
    bool isEnabled = false,
    bool isDiscrete = false,
  }) {
    final trackHeight = sliderTheme.trackHeight ?? 3.0;
    final trackTop = offset.dy + (parentBox.size.height - trackHeight) / 2;
    final trackLeft = offset.dx + horizontalInset;
    final trackWidth =
        math.max(0.0, parentBox.size.width - horizontalInset * 2);
    return Rect.fromLTWH(trackLeft, trackTop, trackWidth, trackHeight);
  }

  @override
  void paint(
    PaintingContext context,
    Offset offset, {
    required RenderBox parentBox,
    required SliderThemeData sliderTheme,
    required Animation<double> enableAnimation,
    required TextDirection textDirection,
    required Offset thumbCenter,
    Offset? secondaryOffset,
    bool isDiscrete = false,
    bool isEnabled = false,
  }) {
    final trackRect = getPreferredRect(
      parentBox: parentBox,
      offset: offset,
      sliderTheme: sliderTheme,
      isEnabled: isEnabled,
      isDiscrete: isDiscrete,
    );
    if (trackRect.width <= 0 || trackRect.height <= 0) return;

    final canvas = context.canvas;
    final radius = Radius.circular(trackRect.height / 2);

    // 1. 底层完整未播胶囊轨道。
    final inactiveColor = isEnabled
        ? (sliderTheme.inactiveTrackColor ?? Colors.white24)
        : (sliderTheme.disabledInactiveTrackColor ?? Colors.white12);
    canvas.drawRRect(
      RRect.fromRectAndRadius(trackRect, radius),
      Paint()..color = inactiveColor,
    );

    if (!isEnabled) return;

    // 2. 已播片段（尊重文字方向）。
    final clampedX = thumbCenter.dx.clamp(trackRect.left, trackRect.right);
    final activeRect = textDirection == TextDirection.rtl
        ? Rect.fromLTRB(
            clampedX, trackRect.top, trackRect.right, trackRect.bottom)
        : Rect.fromLTRB(
            trackRect.left, trackRect.top, clampedX, trackRect.bottom);
    if (activeRect.width <= 0.1) return;

    final activeRRect = RRect.fromRectAndRadius(activeRect, radius);

    // 拖拽时的细微柔光。
    if (glowColor != null && glowSigma > 0) {
      canvas.drawRRect(
        activeRRect,
        Paint()
          ..color = glowColor!
          ..maskFilter = MaskFilter.blur(BlurStyle.normal, glowSigma),
      );
    }

    final activePaint = Paint();
    if (activeGradient != null) {
      activePaint.shader = activeGradient!.createShader(activeRect);
    } else {
      activePaint.color = sliderTheme.activeTrackColor ?? Colors.white;
    }
    canvas.drawRRect(activeRRect, activePaint);
  }
}

/// 精致圆形手柄：静息时纤细克制（或隐身），悬停/拖动时柔光扩散，
/// 品牌模式下绘制白芯红环（网易云桌面端样式）。
class YxGlowThumbShape extends SliderComponentShape {
  const YxGlowThumbShape({
    required this.radius,
    this.haloRadius = 0,
    required this.fillColor,
    this.ringColor,
    this.ringWidth = 0,
    this.haloColor,
    this.shadowColor,
  });

  final double radius;
  final double haloRadius;
  final Color fillColor;
  final Color? ringColor;
  final double ringWidth;
  final Color? haloColor;
  final Color? shadowColor;

  @override
  Size getPreferredSize(bool isEnabled, bool isDiscrete) =>
      Size.fromRadius(math.max(radius, 1.0));

  @override
  void paint(
    PaintingContext context,
    Offset center, {
    required Animation<double> activationAnimation,
    required Animation<double> enableAnimation,
    required bool isDiscrete,
    required TextPainter labelPainter,
    required RenderBox parentBox,
    required SliderThemeData sliderTheme,
    required TextDirection textDirection,
    required double value,
    required double textScaleFactor,
    required Size sizeWithOverflow,
  }) {
    if (radius <= 0.1) return;
    final canvas = context.canvas;

    // 1. 悬停/拖动外光晕。
    if (haloColor != null && haloRadius > radius) {
      canvas.drawCircle(
        center,
        haloRadius,
        Paint()..color = haloColor!,
      );
    }

    // 2. 轻微立体投影，让手柄在浅/深背景上都有边缘层次。
    if (shadowColor != null) {
      canvas.drawCircle(
        center + const Offset(0, 1),
        radius,
        Paint()
          ..color = shadowColor!
          ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 2.5),
      );
    }

    // 3. 主体圆点。
    canvas.drawCircle(center, radius, Paint()..color = fillColor);

    // 4. 品牌描边环（桌面白芯红环）。
    if (ringColor != null && ringWidth > 0 && radius > ringWidth) {
      canvas.drawCircle(
        center,
        radius - ringWidth / 2,
        Paint()
          ..color = ringColor!
          ..style = PaintingStyle.stroke
          ..strokeWidth = ringWidth,
      );
    }
  }
}

/// 统一的曲目时间格式 `mm:ss`（补零），播放栏与播放页共用。
String formatTrackTime(int ms) {
  final s = math.max(0, ms ~/ 1000);
  return '${(s ~/ 60).toString().padLeft(2, '0')}:'
      '${(s % 60).toString().padLeft(2, '0')}';
}

double lerpDouble(double a, double b, double t) => a + (b - a) * t;
