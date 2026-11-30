// §7.1 播放页歌词区：lyricsProvider 直接 override 成给定的歌词（解析在核心，
// 已由 core/tests/test_lyrics.cpp 覆盖），这里测「画对、滚对、点得动」。
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'package:yinxia/core/models/lyrics.dart';
import 'package:yinxia/playback/player_providers.dart';
import 'package:yinxia/ui/playback/lyrics_view.dart';
import 'package:yinxia/ui/playback/player_page.dart';

import '../fake_player.dart';

Lyrics synced(int count, {int stepMs = 1000}) => Lyrics(
      source: 'sidecar',
      synced: true,
      lines: [
        for (var i = 0; i < count; i++)
          LyricLine(timeMs: (i + 1) * stepMs, text: 'line $i'),
      ],
    );

void main() {
  Future<void> pumpView(
    WidgetTester tester, {
    required Lyrics lyrics,
    String? trackId = 't1',
    int positionMs = 0,
    bool isPreview = false,
    ValueChanged<int>? onSeek,
  }) async {
    await tester.pumpWidget(ProviderScope(
      overrides: [lyricsProvider.overrideWith((ref, id) async => lyrics)],
      child: MaterialApp(
        home: Scaffold(
          body: SizedBox(
            height: 300,
            child: LyricsView(
              trackId: trackId,
              positionMs: positionMs,
              isPreview: isPreview,
              onSeek: onSeek ?? (_) {},
            ),
          ),
        ),
      ),
    ));
    await tester.pump();
    await tester.pumpAndSettle();
  }

  // 最近的那个：Material/Scaffold 自己也套着 AnimatedDefaultTextStyle。
  FontWeight? weightOf(WidgetTester tester, String text) => tester
      .widgetList<AnimatedDefaultTextStyle>(find.ancestor(
          of: find.text(text), matching: find.byType(AnimatedDefaultTextStyle)))
      .first
      .style
      .fontWeight;

  double scrollOffset(WidgetTester tester) =>
      tester.state<ScrollableState>(find.byType(Scrollable)).position.pixels;

  testWidgets('当前句高亮，跟着进度走', (tester) async {
    final lyrics = synced(5);
    await pumpView(tester, lyrics: lyrics, positionMs: 2500);
    expect(weightOf(tester, 'line 1'), FontWeight.w600);
    expect(weightOf(tester, 'line 0'), isNot(FontWeight.w600));

    await pumpView(tester, lyrics: lyrics, positionMs: 4200);
    expect(weightOf(tester, 'line 3'), FontWeight.w600);
    expect(weightOf(tester, 'line 1'), isNot(FontWeight.w600));
  });

  testWidgets('前奏阶段没有高亮', (tester) async {
    await pumpView(tester, lyrics: synced(3), positionMs: 100);
    for (var i = 0; i < 3; i++) {
      expect(weightOf(tester, 'line $i'), isNot(FontWeight.w600));
    }
  });

  testWidgets('当前句滚到视口正中', (tester) async {
    final lyrics = synced(60);
    await pumpView(tester, lyrics: lyrics, positionMs: 40500);
    final viewport = tester.getRect(find.byType(Scrollable));
    expect(tester.getCenter(find.text('line 39')).dy,
        moreOrLessEquals(viewport.center.dy, epsilon: 2));

    // 换句之后动画滚过去。
    await pumpView(tester, lyrics: lyrics, positionMs: 50500);
    expect(tester.getCenter(find.text('line 49')).dy,
        moreOrLessEquals(viewport.center.dy, epsilon: 2));
  });

  testWidgets('用户拖过之后不被拽回当前句', (tester) async {
    final lyrics = synced(60);
    await pumpView(tester, lyrics: lyrics, positionMs: 30500);
    final before = scrollOffset(tester);

    await tester.drag(find.byType(Scrollable), const Offset(0, 400));
    await tester.pumpAndSettle();
    final dragged = scrollOffset(tester);
    expect(dragged, lessThan(before));

    await pumpView(tester, lyrics: lyrics, positionMs: 31500);
    expect(scrollOffset(tester), dragged);
    // 高亮照常往前走，只是不滚。
    expect(weightOf(tester, 'line 30'), FontWeight.w600);
  });

  testWidgets('点某一句跳到它的时刻', (tester) async {
    final seeks = <int>[];
    await pumpView(tester, lyrics: synced(3), positionMs: 1000, onSeek: seeks.add);
    await tester.tap(find.text('line 2'));
    await tester.pump();
    expect(seeks, [3000]);
  });

  testWidgets('纯文本歌词静态展示', (tester) async {
    await pumpView(
      tester,
      lyrics: const Lyrics(source: 'embedded', synced: false, lines: [
        LyricLine(timeMs: null, text: 'first'),
        LyricLine(timeMs: null, text: 'second'),
      ]),
    );
    expect(find.text('first'), findsOneWidget);
    expect(find.text('second'), findsOneWidget);
    expect(find.text('歌词未带时间轴，不随播放滚动'), findsOneWidget);
  });

  testWidgets('没有歌词：给出放 .lrc 的提示', (tester) async {
    await pumpView(tester, lyrics: Lyrics.none);
    expect(find.text('暂无歌词'), findsOneWidget);
    expect(find.text('把同名的 .lrc 文件放在歌曲旁边即可显示'), findsOneWidget);
  });

  testWidgets('在线试听单独说明', (tester) async {
    await pumpView(tester, lyrics: synced(3), trackId: null, isPreview: true);
    expect(find.text('在线试听没有歌词'), findsOneWidget);
    expect(find.text('line 0'), findsNothing);
  });

  group('播放页布局', () {
    Future<FakePlayer> pumpPage(WidgetTester tester, Size size) async {
      tester.view.physicalSize = size;
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);

      final player = FakePlayer(paths: (id) => '/music/$id.mp3');
      await tester.pumpWidget(ProviderScope(
        overrides: [
          ...player.overrides,
          lyricsProvider.overrideWith((ref, id) async => synced(3)),
        ],
        child: const MaterialApp(home: PlayerPage()),
      ));
      await player.service.playQueue(['a']);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      return player;
    }

    testWidgets('宽屏：封面和歌词并排', (tester) async {
      await pumpPage(tester, const Size(1200, 800));
      expect(find.byIcon(Icons.music_note), findsOneWidget);
      expect(find.text('line 0'), findsOneWidget);
      expect(find.byTooltip('显示歌词'), findsNothing);
    });

    testWidgets('窄屏：点封面切到歌词，再点按钮切回', (tester) async {
      await pumpPage(tester, const Size(400, 900));
      expect(find.text('line 0'), findsNothing);

      await tester.tap(find.byIcon(Icons.music_note));
      await tester.pumpAndSettle();
      expect(find.text('line 0'), findsOneWidget);
      expect(find.byIcon(Icons.music_note), findsNothing);

      await tester.tap(find.byTooltip('显示封面'));
      await tester.pumpAndSettle();
      expect(find.byIcon(Icons.music_note), findsOneWidget);
      expect(find.text('line 0'), findsNothing);
    });
  });
}
