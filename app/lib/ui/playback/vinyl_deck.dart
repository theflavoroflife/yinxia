// design.md §7.1：播放页的唱盘。用程序绘制唱片与唱针，封面由调用方提供。
// [VinylDisc] 是唱片本体（会转的那一张，不带唱针），手机端的迷你播放栏也用
// 它（player_bar.dart，§7.1 落地注「手机端重排」）；[VinylDeck] 在它右边
// 加一根唱针。
import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';

import '../theme/theme.dart';

/// 封面占唱片直径的比例。
const double _labelRatio = .5;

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
              IgnorePointer(
                child: Center(
                  child: Container(
                    width: size * .03,
                    height: size * .03,
                    decoration: BoxDecoration(
                      shape: BoxShape.circle,
                      color: YxVinyl.shell,
                      border: Border.all(color: YxVinyl.edge),
                    ),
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
    final colors = YxColors.of(context);
    return AspectRatio(
      aspectRatio: 1,
      child: LayoutBuilder(builder: (context, available) {
        final size = available.maxWidth;
        final disc = size * .83;
        final pivot = size * .073;
        return Stack(
          clipBehavior: Clip.none,
          children: [
            Positioned(
              top: size * .105,
              left: size * .032,
              width: disc,
              height: disc,
              child: VinylDisc(playing: widget.playing, label: widget.label),
            ),
            Positioned(
              right: size * .075,
              top: size * .04,
              child: IgnorePointer(
                child: Stack(
                  clipBehavior: Clip.none,
                  children: [
                    SizedBox.square(
                      dimension: pivot,
                      child: DecoratedBox(
                        decoration: BoxDecoration(
                          shape: BoxShape.circle,
                          color: colors.fill,
                          border: Border.all(color: colors.divider),
                        ),
                      ),
                    ),
                    Positioned(
                      top: pivot / 2,
                      left: pivot / 2,
                      child: TweenAnimationBuilder<double>(
                        tween: Tween(end: widget.playing ? .78 : -.2),
                        duration: MediaQuery.disableAnimationsOf(context)
                            ? Duration.zero
                            : const Duration(milliseconds: 380),
                        curve: Curves.easeInOutCubic,
                        child: CustomPaint(
                          size: Size(size * .106, size * .46),
                          painter:
                              _ArmPainter(colors.textSecondary, colors.primary),
                        ),
                        builder: (context, angle, child) => Transform.rotate(
                          angle: angle,
                          alignment: Alignment.topLeft,
                          child: child,
                        ),
                      ),
                    ),
                    Positioned.fill(
                      child: Center(
                        child: Container(
                          width: pivot * .37,
                          height: pivot * .37,
                          decoration: BoxDecoration(
                            shape: BoxShape.circle,
                            color: colors.textTertiary,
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
    canvas.drawCircle(center, radius * .982, Paint()..color = YxVinyl.shell);
    final groove = Paint()
      ..color = YxVinyl.groove
      ..style = PaintingStyle.stroke
      ..strokeWidth = math.max(.35, size.width / 620);
    for (var i = 0; i < 36; i++) {
      canvas.drawCircle(center, radius * (.52 + .45 * i / 36), groove);
    }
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
  const _ArmPainter(this.metal, this.accent);
  final Color metal;
  final Color accent;

  @override
  void paint(Canvas canvas, Size size) {
    final w = size.width;
    final h = size.height;
    final arm = Path()
      ..moveTo(0, 0)
      ..lineTo(0, h * .62)
      ..quadraticBezierTo(0, h * .74, w * .38, h * .83)
      ..lineTo(w * .65, h * .92);
    canvas.drawPath(
        arm,
        Paint()
          ..color = metal
          ..style = PaintingStyle.stroke
          ..strokeWidth = w * .12
          ..strokeCap = StrokeCap.round);
    canvas.drawRRect(
        RRect.fromRectAndRadius(
            Rect.fromCenter(
                center: Offset(w * .67, h * .92),
                width: w * .36,
                height: h * .17),
            Radius.circular(w * .10)),
        Paint()..color = metal);
    canvas.drawCircle(
        Offset(w * .68, h * .967), w * .065, Paint()..color = accent);
  }

  @override
  bool shouldRepaint(covariant _ArmPainter oldDelegate) =>
      oldDelegate.metal != metal || oldDelegate.accent != accent;
}
