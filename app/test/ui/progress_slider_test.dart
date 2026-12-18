// YxProgressSlider 单元测试：
//   · 轨道在 horizontalInset=0 时与容器左右严格齐平；
//   · 拖拽期间实时通过 onScrubbingChanged 预览时间并显示悬浮气泡，松手才提交一次 onSeek；
//   · durationMs <= 0 时禁用拖拽；
//   · formatTrackTime 边界格式正确。
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:yinxia/ui/playback/progress_slider.dart';
import 'package:yinxia/ui/theme/theme.dart';

void main() {
  test('formatTrackTime 补零格式与边界值', () {
    expect(formatTrackTime(-5000), '00:00');
    expect(formatTrackTime(0), '00:00');
    expect(formatTrackTime(65000), '01:05');
    expect(formatTrackTime(200000), '03:20');
    expect(formatTrackTime(3661000), '61:01');
  });

  testWidgets('拖动时实时预览并展示气泡，松手才提交一次 onSeek', (tester) async {
    final previews = <int?>[];
    final commits = <int>[];

    await tester.pumpWidget(
      MaterialApp(
        theme: buildYxDarkTheme(),
        home: Scaffold(
          body: Center(
            child: SizedBox(
              width: 300,
              child: YxProgressSlider(
                positionMs: 30000,
                durationMs: 200000,
                style: YxProgressStyle.atmosphere,
                showDragTooltip: true,
                onScrubbingChanged: previews.add,
                onSeek: commits.add,
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pump();

    final sliderRect = tester.getRect(find.byType(YxProgressSlider));
    final gesture = await tester.startGesture(
      Offset(sliderRect.left + sliderRect.width * 0.2, sliderRect.center.dy),
    );
    await tester.pump();

    // 按下拖到 75% 附近：期间不触发 onSeek，但实时回调 onScrubbingChanged 并浮现气泡。
    await gesture.moveTo(
      Offset(sliderRect.left + sliderRect.width * 0.75, sliderRect.center.dy),
    );
    await tester.pump(const Duration(milliseconds: 80));

    expect(commits, isEmpty, reason: '拖动未松手前不应对后端频繁 seek');
    expect(previews.whereType<int>(), isNotEmpty);
    final lastPreview = previews.whereType<int>().last;
    expect(lastPreview, inInclusiveRange(130000, 170000));
    expect(find.text(formatTrackTime(lastPreview)), findsOneWidget);

    // 松手：清空预览气泡并提交一次最终位置。
    await gesture.up();
    await tester.pump(const Duration(milliseconds: 200));

    expect(previews.last, isNull);
    expect(commits, hasLength(1));
    expect(commits.single, inInclusiveRange(130000, 170000));
  });

  testWidgets('durationMs 为 0 时禁用拖动', (tester) async {
    final commits = <int>[];
    final previews = <int?>[];

    await tester.pumpWidget(
      MaterialApp(
        theme: buildYxLightTheme(),
        home: Scaffold(
          body: Center(
            child: SizedBox(
              width: 240,
              child: YxProgressSlider(
                positionMs: 0,
                durationMs: 0,
                onScrubbingChanged: previews.add,
                onSeek: commits.add,
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pump();

    await tester.drag(find.byType(Slider), const Offset(100, 0));
    await tester.pump();

    expect(commits, isEmpty);
    expect(previews, isEmpty);
  });

  testWidgets('轨道与父容器左右像素级齐平（无多余 24px 留白）', (tester) async {
    await tester.pumpWidget(
      MaterialApp(
        theme: buildYxDarkTheme(),
        home: Scaffold(
          body: Center(
            child: SizedBox(
              width: 300,
              child: YxProgressSlider(
                positionMs: 50000,
                durationMs: 100000,
                onSeek: (_) {},
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pump();

    final sliderBox = tester.renderObject<RenderBox>(find.byType(Slider));
    const trackShape = YxPillSliderTrackShape(horizontalInset: 0);
    final rect = trackShape.getPreferredRect(
      parentBox: sliderBox,
      sliderTheme: const SliderThemeData(trackHeight: 2.5),
      isEnabled: true,
    );
    expect(rect.left, 0.0);
    expect(rect.right, 300.0);
    expect(rect.height, 2.5);
  });
}
