// design.md §7.1：唱片随播放转动，暂停和系统减少动态效果时保持静止。
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:yinxia/ui/playback/vinyl_deck.dart';

void main() {
  testWidgets('唱片继续播放时转动，暂停保留角度，减少动态效果时停止', (tester) async {
    Future<void> pumpDeck({required bool playing, bool reduceMotion = false}) =>
        tester.pumpWidget(MaterialApp(
          home: MediaQuery(
            data: MediaQueryData(disableAnimations: reduceMotion),
            child: Center(
              child: SizedBox(
                width: 300,
                child:
                    VinylDeck(playing: playing, label: const SizedBox.expand()),
              ),
            ),
          ),
        ));

    double angle() => tester
        .widget<RotationTransition>(find.byType(RotationTransition))
        .turns
        .value;

    await pumpDeck(playing: true);
    await tester.pump(const Duration(seconds: 2));
    expect(angle(), greaterThan(0));
    final pausedAt = angle();

    await pumpDeck(playing: false);
    await tester.pump(const Duration(seconds: 2));
    expect(angle(), pausedAt);

    await pumpDeck(playing: true);
    await tester.pump(const Duration(seconds: 2));
    expect(angle(), greaterThan(pausedAt));
    final reducedAt = angle();

    await pumpDeck(playing: true, reduceMotion: true);
    await tester.pump(const Duration(seconds: 2));
    expect(angle(), reducedAt);
  });
}
