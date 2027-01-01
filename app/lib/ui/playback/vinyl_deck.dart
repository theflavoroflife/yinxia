// design.md §7.1：播放页的唱盘。用程序绘制唱片与唱针，封面由调用方提供。
// [VinylDisc] 是唱片本体（会转的那一张，不带唱针），手机端的迷你播放栏也用
// 它（player_bar.dart，§7.1 落地注「手机端重排」）；[VinylDeck] 在它右边
// 加一根唱针。
import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';

import '../theme/theme.dart';

/// 封面占唱片直径的比例（参照网易云黑胶唱盘，封面大气居中）。
const double _labelRatio = .62;

/// 唱片本体：一圈圈纹路 + 中间跟着转的封面（[label]），没有唱针。铺满调用方
/// 给它的方块。播放时转，暂停停在当时的角度，系统「减少动态效果」时不转。
///
/// 只有封面在转：纹路是同心圆，转不转看不出来；高光也不该跟着转（它是环境
/// 光照在唱片上的反射）。唱片自己带一层 `RepaintBoundary`：转的时候每帧要
/// 重画的只是唱片这一层，外面的播放栏 / 播放页不跟着重画。
class VinylDisc extends StatefulWidget {
  const VinylDisc({
    super.key,
    required this.playing,
    required this.label,
  });

  final bool playing;

  /// 中间那块封面，会被裁成圆、按 [labelSizeOf] 的大小摆。
  final Widget label;

  /// 直径 [discSize] 的唱片，中间那块封面有多大。
  static double labelSizeOf(double discSize) => discSize * _labelRatio;

  @override
  State<VinylDisc> createState() => _VinylDiscState();
}

class _VinylDiscState extends State<VinylDisc>
    with SingleTickerProviderStateMixin {
  late final AnimationController _rotation =
      AnimationController(vsync: this, duration: const Duration(seconds: 12));
  bool _reduceMotion = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _reduceMotion = MediaQuery.disableAnimationsOf(context);
    _updateRotation();
  }

  @override
  void didUpdateWidget(covariant VinylDisc oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.playing != widget.playing) _updateRotation();
  }

  void _updateRotation() {
    if (widget.playing && !_reduceMotion) {
      if (!_rotation.isAnimating) _rotation.repeat();
    } else if (_rotation.isAnimating) {
      _rotation.stop();
    }
  }

  @override
  void dispose() {
    _rotation.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(builder: (context, available) {
      final size = available.biggest.shortestSide;
      final label = size * _labelRatio;
      return RepaintBoundary(
        child: DecoratedBox(
          decoration: BoxDecoration(
            shape: BoxShape.circle,
            boxShadow: [
              BoxShadow(
                  color: YxVinyl.shadow,
                  blurRadius: size * .066,
                  offset: Offset(0, size * .042)),
            ],
          ),
          child: Stack(
            fit: StackFit.expand,
            children: [
              const CustomPaint(painter: _DiscPainter()),
              Center(
                child: RotationTransition(
                  turns: _rotation,
                  child: Container(
                    width: label,
                    height: label,
                    decoration: BoxDecoration(
                        shape: BoxShape.circle,
                        border: Border.all(
                            color: YxVinyl.edge,
                            width: math.max(.8, label * .016))),
                    child: ClipOval(child: widget.label),
                  ),
                ),
              ),
            ],
          ),
        ),
      );
    });
  }
}

class VinylDeck extends StatefulWidget {
  const VinylDeck({
    super.key,
    required this.playing,
    required this.label,
  });

  final bool playing;
  final Widget label;

  @override
  State<VinylDeck> createState() => _VinylDeckState();
}

class _VinylDeckState extends State<VinylDeck> {
  @override
  Widget build(BuildContext context) {
    final darkSurface = Theme.of(context).brightness == Brightness.dark;
    final armColor =
        darkSurface ? YxVinyl.armWhite : YxColors.of(context).textSecondary;
    final pivotRingColor =
        darkSurface ? YxVinyl.armWhite : YxColors.of(context).fill;
    final pivotBorderColor =
        darkSurface ? const Color(0x33FFFFFF) : YxColors.of(context).divider;
    final pivotPinColor =
        darkSurface ? YxVinyl.armPin : YxColors.of(context).textTertiary;

    return AspectRatio(
      aspectRatio: 1,
      child: LayoutBuilder(builder: (context, available) {
        final size = available.maxWidth;
        final halo = size * .83;
        final disc = size * .78;
        final pivot = size * .078;
        final discTop = size * .165;
        final haloTop = discTop - (halo - disc) / 2;
        return Stack(
          clipBehavior: Clip.none,
          children: [
            // 唱片外圈半透明光环（绝对水平居中）。
            Positioned(
              top: haloTop,
              left: (size - halo) / 2,
              width: halo,
              height: halo,
              child: const IgnorePointer(
                child: DecoratedBox(
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    color: YxVinyl.halo,
                  ),
                ),
              ),
            ),
            // 黑胶唱片本体：严格水平居中。
            Positioned(
              top: discTop,
              left: (size - disc) / 2,
              width: disc,
              height: disc,
              child: VinylDisc(playing: widget.playing, label: widget.label),
            ),
            // 顶部正中唱臂：播放时自然落到黑胶盘面右侧纹路，暂停时抬起离开盘面。
            Positioned(
              left: (size - pivot) / 2,
              top: size * .018,
              child: IgnorePointer(
                child: Stack(
                  clipBehavior: Clip.none,
                  children: [
                    Positioned(
                      top: pivot / 2,
                      left: pivot / 2,
                      child: TweenAnimationBuilder<double>(
                        tween: Tween(end: widget.playing ? -.16 : -.58),
                        duration: MediaQuery.disableAnimationsOf(context)
                            ? Duration.zero
                            : const Duration(milliseconds: 380),
                        curve: Curves.easeInOutCubic,
                        child: CustomPaint(
                          size: Size(size * .28, size * .36),
                          painter: _ArmPainter(armColor, darkSurface),
                        ),
                        builder: (context, angle, child) => Transform.rotate(
                          angle: angle,
                          alignment: Alignment.topLeft,
                          child: child,
                        ),
                      ),
                    ),
                    SizedBox.square(
                      dimension: pivot,
                      child: DecoratedBox(
                        decoration: BoxDecoration(
                          shape: BoxShape.circle,
                          color: pivotRingColor,
                          border:
                              Border.all(color: pivotBorderColor, width: 1.5),
                          boxShadow: const [
                            BoxShadow(
                              color: YxVinyl.armShadow,
                              blurRadius: 6,
                              offset: Offset(0, 2),
                            ),
                          ],
                        ),
                      ),
                    ),
                    Positioned.fill(
                      child: Center(
                        child: Container(
                          width: pivot * .38,
                          height: pivot * .38,
                          decoration: BoxDecoration(
                            shape: BoxShape.circle,
                            color: pivotPinColor,
                          ),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ],
        );
      }),
    );
  }
}

class _DiscPainter extends CustomPainter {
  const _DiscPainter();

  @override
  void paint(Canvas canvas, Size size) {
    final center = size.center(Offset.zero);
    final radius = size.width / 2;
    final bounds = Rect.fromCircle(center: center, radius: radius);
    canvas.drawCircle(center, radius, Paint()..color = YxVinyl.edge);
    canvas.drawCircle(center, radius * .984, Paint()..color = YxVinyl.shell);
    // 更细腻的黑胶同心音轨纹路（大尺寸 PC 盘面下更有质感）。
    final groove = Paint()
      ..color = YxVinyl.groove
      ..style = PaintingStyle.stroke
      ..strokeWidth = math.max(.35, size.width / 680);
    for (var i = 0; i < 36; i++) {
      canvas.drawCircle(center, radius * (.635 + .335 * i / 36), groove);
    }
    // 盘面外沿一道极细的高光倒角圈。
    canvas.drawCircle(
      center,
      radius * .982,
      Paint()
        ..color = Colors.white.withValues(alpha: .07)
        ..style = PaintingStyle.stroke
        ..strokeWidth = math.max(.6, size.width / 420),
    );
    const transparent = Colors.transparent;
    final highlights = Paint()
      ..shader = const SweepGradient(
        colors: [
          transparent,
          YxVinyl.reflection,
          transparent,
          transparent,
          YxVinyl.reflection,
          transparent,
          transparent,
        ],
        stops: [0, .12, .21, .44, .62, .75, 1],
      ).createShader(bounds);
    canvas.drawCircle(center, radius * .98, highlights);
  }

  @override
  bool shouldRepaint(covariant _DiscPainter oldDelegate) => false;
}

class _ArmPainter extends CustomPainter {
  const _ArmPainter(this.metal, this.withShadow);
  final Color metal;
  final bool withShadow;

  @override
  void paint(Canvas canvas, Size size) {
    final w = size.width;
    final h = size.height;
    final strokeW = math.max(3.0, w * .068);
    // 顶部正中垂下后向右下方弯折的经典黑胶唱臂轮廓。
    final arm = Path()
      ..moveTo(0, 0)
      ..lineTo(w * .18, h * .58)
      ..quadraticBezierTo(w * .23, h * .70, w * .42, h * .79)
      ..lineTo(w * .74, h * .92);

    if (withShadow) {
      canvas.save();
      canvas.translate(2, 4);
      canvas.drawPath(
        arm,
        Paint()
          ..color = YxVinyl.armShadow
          ..style = PaintingStyle.stroke
          ..strokeWidth = strokeW + 1.5
          ..strokeCap = StrokeCap.round
          ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 3),
      );
      canvas.restore();
    }

    canvas.drawPath(
      arm,
      Paint()
        ..color = metal
        ..style = PaintingStyle.stroke
        ..strokeWidth = strokeW
        ..strokeCap = StrokeCap.round,
    );

    // 唱头外壳（沿唱臂末端倾角略微偏转）。
    canvas.save();
    canvas.translate(w * .74, h * .92);
    canvas.rotate(0.42);
    final head = RRect.fromRectAndRadius(
      Rect.fromCenter(
        center: Offset.zero,
        width: w * .28,
        height: h * .11,
      ),
      Radius.circular(strokeW * .6),
    );
    if (withShadow) {
      canvas.drawRRect(
        head.shift(const Offset(1.5, 3)),
        Paint()
          ..color = YxVinyl.armShadow
          ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 2.5),
      );
    }
    canvas.drawRRect(head, Paint()..color = metal);
    // 唱头饰条。
    canvas.drawLine(
      Offset(-w * .08, -h * .018),
      Offset(w * .08, -h * .018),
      Paint()
        ..color = YxVinyl.armPin.withValues(alpha: .35)
        ..strokeWidth = math.max(1.0, strokeW * .25)
        ..strokeCap = StrokeCap.round,
    );
    canvas.restore();
  }

  @override
  bool shouldRepaint(covariant _ArmPainter oldDelegate) =>
      oldDelegate.metal != metal || oldDelegate.withShadow != withShadow;
}
