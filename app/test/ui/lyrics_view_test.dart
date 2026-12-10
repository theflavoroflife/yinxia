// §7.1 播放页歌词区：lyricsProvider 直接 override 成给定的歌词（解析在核心，
// 已由 core/tests/test_lyrics.cpp 覆盖），这里测「画对、滚对、点得动」，外加
// 译文行、逐字上色和在线歌词的出处栏 / 重新搜索 / 保存。
import 'dart:async';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'package:yinxia/core/ffi/core_client.dart';
import 'package:yinxia/core/models/library.dart';
import 'package:yinxia/core/models/lyrics.dart';
import 'package:yinxia/core/models/track.dart';
import 'package:yinxia/features/discover/data/source_http.dart';
import 'package:yinxia/features/library/data/library_repository.dart';
import 'package:yinxia/features/library/providers.dart';
import 'package:yinxia/platform/desktop_host.dart';
import 'package:yinxia/features/lyrics/lyric_match.dart';
import 'package:yinxia/features/lyrics/lyrics_service.dart';
import 'package:yinxia/features/lyrics/online_lyrics.dart';
import 'package:yinxia/features/lyrics/providers.dart';
import 'package:yinxia/playback/player_providers.dart';
import 'package:yinxia/ui/playback/lyrics_view.dart';
import 'package:yinxia/ui/playback/player_page.dart';
import 'package:yinxia/ui/theme/theme.dart';

import '../core_test_util.dart' show deleteTempDir;
import '../fake_player.dart';
import '../fake_desktop_host.dart';
import '../features/lyrics/fakes.dart';

Lyrics synced(int count, {int stepMs = 1000}) => Lyrics(
      source: 'sidecar',
      synced: true,
      lines: [
        for (var i = 0; i < count; i++)
          LyricLine(timeMs: (i + 1) * stepMs, text: 'line $i'),
      ],
    );

/// 只认 t1、文件在 [root] 下的一首歌。
class _FakeRepo extends LibraryRepository {
  _FakeRepo(this.track, this.root) : super(_NoCore());

  final Track track;
  final String root;

  @override
  Future<Track> getTrack(String id) async =>
      id == track.id ? track : throw StateError('no such track');

  @override
  Future<List<LibraryRoot>> roots() async => [fakeRoot(root, id: track.rootId)];
}

class _NoCore implements CoreClient {
  @override
  dynamic noSuchMethod(Invocation invocation) => throw UnimplementedError();
}

void main() {
  Future<void> pumpView(
    WidgetTester tester, {
    required Lyrics lyrics,
    String? trackId = 't1',
    int positionMs = 0,
    bool isPreview = false,
    bool online = false,
    bool playing = false,
    ValueChanged<int>? onSeek,
    List<Override> overrides = const [],
    Future<Lyrics> Function(String id)? load,
  }) async {
    await tester.pumpWidget(ProviderScope(
      overrides: [
        lyricsOnlineProvider.overrideWithValue(online),
        lyricsProvider.overrideWith(
            (ref, id) => load != null ? load(id) : Future.value(lyrics)),
        ...overrides,
      ],
      child: MaterialApp(
        home: Scaffold(
          body: SizedBox(
            height: 300,
            child: LyricsView(
              trackId: trackId,
              positionMs: positionMs,
              isPreview: isPreview,
              playing: playing,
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
  TextStyle styleOf(WidgetTester tester, String text) => tester
      .widgetList<AnimatedDefaultTextStyle>(find.ancestor(
          of: find.text(text), matching: find.byType(AnimatedDefaultTextStyle)))
      .first
      .style;

  FontWeight? weightOf(WidgetTester tester, String text) =>
      styleOf(tester, text).fontWeight;

  /// 逐字上色的那一行（Text.rich）切出来的几段文字和颜色。
  List<TextSpan> spansOf(WidgetTester tester, String text) {
    final rich = tester.widget<RichText>(find.byWidgetPredicate(
        (w) => w is RichText && w.text.toPlainText() == text));
    // Text.rich 把传进去的 span 包了一层（带默认文字样式的那层外壳）。
    var span = rich.text;
    final inner = span is TextSpan ? span.children : null;
    if (inner != null &&
        inner.length == 1 &&
        inner.first is TextSpan &&
        (inner.first as TextSpan).children != null) {
      span = inner.first as TextSpan;
    }
    return [
      for (final s
          in (span is TextSpan ? span.children : null) ?? const <InlineSpan>[])
        s as TextSpan,
    ];
  }

  Color accentOf(WidgetTester tester) =>
      Theme.of(tester.element(find.byType(LyricsView))).colorScheme.primary;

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
    await pumpView(tester,
        lyrics: synced(3), positionMs: 1000, onSeek: seeks.add);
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
    // 在线歌词关着：没有「重新搜索」。
    expect(find.text('重新搜索'), findsNothing);
  });

  testWidgets('在线试听单独说明', (tester) async {
    await pumpView(tester, lyrics: synced(3), trackId: null, isPreview: true);
    expect(find.text('在线试听没有歌词'), findsOneWidget);
    expect(find.text('line 0'), findsNothing);
  });

  group('译文行', () {
    const bilingual = Lyrics(source: 'online', synced: true, lines: [
      LyricLine(timeMs: 1000, text: 'Hello'),
      LyricLine(timeMs: 1000, text: '你好', kind: LyricKind.translation),
      LyricLine(timeMs: 3000, text: 'World'),
      LyricLine(timeMs: 3000, text: '世界', kind: LyricKind.translation),
    ]);

    testWidgets('跟原文一起点亮：只换色，不加粗，字号小一档', (tester) async {
      await pumpView(tester, lyrics: bilingual, positionMs: 2000, online: true);
      final accent = accentOf(tester);
      final secondary =
          YxColors.of(tester.element(find.byType(LyricsView))).textSecondary;

      final original = styleOf(tester, 'Hello');
      final translation = styleOf(tester, '你好');
      expect(original.fontWeight, FontWeight.w600);
      expect(translation.fontWeight, isNot(FontWeight.w600));
      expect(translation.fontSize, lessThan(original.fontSize!));
      expect(translation.color, accent);

      // 没轮到的那一组还是次要色。
      expect(styleOf(tester, '世界').color, secondary);
      expect(weightOf(tester, 'World'), isNot(FontWeight.w600));
    });

    testWidgets('点译文行也跳到那一组的时刻', (tester) async {
      final seeks = <int>[];
      await pumpView(tester,
          lyrics: bilingual, positionMs: 0, onSeek: seeks.add);
      await tester.tap(find.text('世界'));
      await tester.pump();
      expect(seeks, [3000]);
    });
  });

  group('逐字上色', () {
    const karaoke = Lyrics(source: 'sidecar', synced: true, lines: [
      LyricLine(timeMs: 0, text: 'Hello world', words: [
        LyricWord(timeMs: 0, text: 'Hel'),
        LyricWord(timeMs: 500, text: 'lo '),
        LyricWord(timeMs: 1000, text: 'world'),
      ]),
      LyricLine(timeMs: 4000, text: 'next'),
    ]);

    testWidgets('唱过的字、唱到一半的字、没唱的字三种颜色', (tester) async {
      // 750ms：第二个词「lo 」唱到一半。
      await pumpView(tester, lyrics: karaoke, positionMs: 750);
      final accent = accentOf(tester);
      final spans = spansOf(tester, 'Hello world');
      expect(spans.map((s) => s.text).join(), 'Hello world');
      expect(spans, hasLength(3));
      expect(spans[0].text, 'Hell');
      expect(spans[0].style!.color, accent);
      expect(spans[1].text, 'o');
      // 一半：透明度落在待唱（0.38）和唱过（1.0）之间。
      expect(spans[1].style!.color!.a, greaterThan(0.5));
      expect(spans[1].style!.color!.a, lessThan(0.9));
      expect(spans[2].text, ' world');
      expect(spans[2].style!.color!.a, moreOrLessEquals(0.38));
      // 整行都是加粗的：逐字只靠颜色分，免得唱一个字宽一下。
      expect(spans[0].style!.fontWeight, spans[2].style!.fontWeight);
      expect(spans[0].style!.fontWeight, FontWeight.w600);
    });

    testWidgets('这一句唱完之后整行都是唱过的颜色；下一句轮到时它回到普通行', (tester) async {
      await pumpView(tester, lyrics: karaoke, positionMs: 3900);
      final accent = accentOf(tester);
      final spans = spansOf(tester, 'Hello world');
      expect(spans, hasLength(1));
      expect(spans.single.style!.color, accent);

      await pumpView(tester, lyrics: karaoke, positionMs: 4500);
      // 不再是 Text.rich：回到普通 Text，次要色、不加粗。
      expect(find.text('Hello world'), findsOneWidget);
      expect(spansOf(tester, 'Hello world'), isEmpty);
      expect(weightOf(tester, 'Hello world'), isNot(FontWeight.w600));
      expect(weightOf(tester, 'next'), FontWeight.w600);
    });

    testWidgets('点逐字行跳到行首时刻', (tester) async {
      final seeks = <int>[];
      await pumpView(tester,
          lyrics: karaoke, positionMs: 200, onSeek: seeks.add);
      await tester.tap(find.text('Hello world', findRichText: true));
      await tester.pump();
      expect(seeks, [0]);
    });
  });

  group('在线歌词', () {
    const online = Lyrics(
      source: 'online',
      synced: true,
      lines: [
        LyricLine(timeMs: 1000, text: 'Hello'),
        LyricLine(timeMs: 3000, text: 'world'),
      ],
      provider: 'qq',
      providerName: 'QQ 音乐',
    );

    testWidgets('底部标出处，带「重新搜索」和「保存到歌曲旁边」', (tester) async {
      await pumpView(tester, lyrics: online, online: true);
      expect(find.text('歌词来自 QQ 音乐'), findsOneWidget);
      expect(find.byTooltip('换一条'), findsOneWidget);
      expect(find.byTooltip('重新搜索'), findsOneWidget);
      expect(find.byTooltip('保存到歌曲旁边'), findsOneWidget);
    });

    testWidgets('本地歌词不出处栏', (tester) async {
      await pumpView(tester, lyrics: synced(3), online: true);
      expect(find.byTooltip('换一条'), findsNothing);
      expect(find.byTooltip('重新搜索'), findsNothing);
      expect(find.byTooltip('保存到歌曲旁边'), findsNothing);
    });

    testWidgets('网上也没找到：提示里说一声，给「重新搜索」和「选择歌词」', (tester) async {
      await pumpView(tester, lyrics: Lyrics.none, online: true);
      expect(find.text('暂无歌词'), findsOneWidget);
      expect(find.text('网上也没找到'), findsOneWidget);
      expect(find.text('把同名的 .lrc 文件放在歌曲旁边即可显示'), findsOneWidget);
      expect(find.text('重新搜索'), findsOneWidget);
      expect(find.text('选择歌词'), findsOneWidget);
    });

    testWidgets('在线歌词关着：空状态没有「选择歌词」', (tester) async {
      await pumpView(tester, lyrics: Lyrics.none);
      expect(find.text('选择歌词'), findsNothing);
    });

    testWidgets('找得久才出「正在找歌词…」', (tester) async {
      final pending = Completer<Lyrics>();
      await pumpView(tester,
          lyrics: Lyrics.none, online: true, load: (_) => pending.future);
      expect(find.text('正在找歌词…'), findsNothing);

      await tester.pump(const Duration(milliseconds: 500));
      expect(find.text('正在找歌词…'), findsOneWidget);

      pending.complete(synced(2));
      await tester.pumpAndSettle();
      expect(find.text('正在找歌词…'), findsNothing);
      expect(find.text('line 0'), findsOneWidget);
    });

    testWidgets('「重新搜索」：忘掉这首歌的负缓存，重新走一遍本地 → 在线', (tester) async {
      final track = fakeTrack();
      final cache = MemoryLyricsCache();
      var found = false;
      final provider =
          FakeLyricsProvider((_) async => found ? onlineText(kFakeLrc) : null);
      final service = OnlineLyricsService(
          cache: cache, providers: [provider], parse: simpleParse);
      var loads = 0;
      await pumpView(
        tester,
        lyrics: Lyrics.none,
        online: true,
        overrides: [
          libraryRepositoryProvider.overrideWithValue(_FakeRepo(track, '.')),
          lyricsServiceProvider.overrideWith((ref) async => service),
        ],
        load: (_) async {
          loads++;
          return (await service.lookup(LyricsQuery.of(track))) ?? Lyrics.none;
        },
      );
      expect(loads, 1);
      expect(find.text('网上也没找到'), findsOneWidget);
      final key = LyricsQuery.of(track).cacheKey;
      expect(cache.entries[key]?.miss, isTrue); // 「没有」记下了

      // 网上后来有了：点「重新搜索」得把那条负缓存忘掉再问。
      found = true;
      await tester.tap(find.text('重新搜索'));
      await tester.pump();
      await tester.pumpAndSettle();
      expect(loads, 2);
      expect(provider.calls, hasLength(2));
      expect(find.text('Hello'), findsOneWidget);
      expect(find.text('歌词来自 Fake'), findsOneWidget);
      expect(cache.entries[key]?.miss, isFalse);
    });

    // —— 「换一条」：自动匹配挑错了（或者没找到），从搜到的候选里手选 ——

    /// 一台「自动匹配挑的不是用户想要的」的服务：搜到两条（Hello、Hello (Live)），
    /// 自动匹配按分数挑第一条；手选第二条拿到别的词。
    ({
      OnlineLyricsService service,
      FakeLyricsProvider provider,
      MemoryLyricsCache cache,
      Future<Lyrics> Function(String id) load,
    }) wrongMatch() {
      final track = fakeTrack();
      final cache = MemoryLyricsCache();
      final provider = FakeLyricsProvider(
        (_) async => onlineText(kFakeLrc, candidateKey: 'Hello'),
        list: [fakeCandidate('Hello'), fakeCandidate('Hello (Live)')],
        onFetch: (c) async => c.key == 'Hello (Live)'
            ? onlineText('[00:01.00]the right one\n')
            : onlineText(kFakeLrc),
      );
      final service = OnlineLyricsService(
          cache: cache, providers: [provider], parse: simpleParse);
      return (
        service: service,
        provider: provider,
        cache: cache,
        load: (_) async =>
            (await service.lookup(LyricsQuery.of(track))) ?? Lyrics.none,
      );
    }

    List<Override> overridesFor(OnlineLyricsService service,
            {String trackId = 't1'}) =>
        [
          libraryRepositoryProvider
              .overrideWithValue(_FakeRepo(fakeTrack(id: trackId), '.')),
          lyricsServiceProvider.overrideWith((ref) async => service),
        ];

    testWidgets('「换一条」：列出候选（像的在前、标出处和「当前」），选一条就换成它', (tester) async {
      final world = wrongMatch();
      await pumpView(tester,
          lyrics: Lyrics.none,
          online: true,
          overrides: overridesFor(world.service),
          load: world.load);
      expect(find.text('歌词来自 Fake'), findsOneWidget);

      await tester.tap(find.byTooltip('换一条'));
      await tester.pumpAndSettle();
      expect(find.text('选择歌词'), findsOneWidget);
      expect(find.text('按匹配程度排列。选中的会一直用到你点「重新搜索」为止。'), findsOneWidget);
      // 像的排在前面；每行标是哪家的。
      final tiles = tester.widgetList<ListTile>(find.byType(ListTile)).toList();
      expect(tiles.map((t) => t.key), const [
        ValueKey('lyrics-candidate-fake:Hello'),
        ValueKey('lyrics-candidate-fake:Hello (Live)'),
      ]);
      expect(find.text('Adele · 25 · 4:55'), findsNWidgets(2));
      expect(find.text('Fake'), findsNWidgets(2));
      // 现在显示的就是第一条。
      final current =
          find.ancestor(of: find.text('当前'), matching: find.byType(ListTile));
      expect(tester.widget<ListTile>(current).key,
          const ValueKey('lyrics-candidate-fake:Hello'));

      await tester.tap(find.text('Hello (Live)'));
      await tester.pumpAndSettle();
      expect(find.text('选择歌词'), findsNothing);
      expect(find.text('the right one'), findsOneWidget);
      expect(find.text('Hello'), findsNothing);
      expect(find.text('歌词来自 Fake（手动选择）'), findsOneWidget);
      expect(
          world.cache.entries[LyricsQuery.of(fakeTrack()).cacheKey]?.lyrics
              ?.manual,
          isTrue);
      // 重读走缓存：自动匹配只问过那一次，没有再搜。
      expect(world.provider.calls, hasLength(1));
      expect(world.provider.searches, 1);
    });

    testWidgets('「换一条」之后点「重新搜索」：回到自动匹配，出处栏不再标「手动选择」', (tester) async {
      final world = wrongMatch();
      await pumpView(tester,
          lyrics: Lyrics.none,
          online: true,
          overrides: overridesFor(world.service),
          load: world.load);
      await tester.tap(find.byTooltip('换一条'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Hello (Live)'));
      await tester.pumpAndSettle();
      expect(find.text('歌词来自 Fake（手动选择）'), findsOneWidget);

      await tester.tap(find.byTooltip('重新搜索'));
      await tester.pumpAndSettle();
      expect(find.text('歌词来自 Fake'), findsOneWidget);
      expect(find.text('歌词来自 Fake（手动选择）'), findsNothing);
      expect(find.text('Hello'), findsOneWidget);
      expect(world.provider.calls, hasLength(2));
    });

    testWidgets('网上没找到：自动匹配不认的那条也能从「选择歌词」里手选', (tester) async {
      final track = fakeTrack();
      final cache = MemoryLyricsCache();
      final provider = FakeLyricsProvider(
        (_) async => null, // 自动匹配：没有
        // 标题对不上，自动匹配不认；但用户说就是它。
        list: [fakeCandidate('别的歌', artist: '别人')],
        onFetch: (_) async => onlineText(kFakeLrc),
      );
      final service = OnlineLyricsService(
          cache: cache, providers: [provider], parse: simpleParse);
      await pumpView(tester,
          lyrics: Lyrics.none,
          online: true,
          overrides: overridesFor(service),
          load: (_) async =>
              (await service.lookup(LyricsQuery.of(track))) ?? Lyrics.none);
      expect(find.text('网上也没找到'), findsOneWidget);

      await tester.tap(find.text('选择歌词'));
      await tester.pumpAndSettle();
      expect(find.byType(AlertDialog), findsOneWidget);
      expect(find.text('别的歌'), findsOneWidget);
      expect(find.text('别人 · 25 · 4:55'), findsOneWidget);
      expect(find.text('当前'), findsNothing); // 现在没有在线歌词在显示

      await tester.tap(find.text('别的歌'));
      await tester.pumpAndSettle();
      expect(find.byType(AlertDialog), findsNothing);
      expect(find.text('Hello'), findsOneWidget);
      expect(find.text('歌词来自 Fake（手动选择）'), findsOneWidget);
      expect(find.text('网上也没找到'), findsNothing);
      final key = LyricsQuery.of(track).cacheKey;
      expect(cache.entries[key]?.miss, isFalse);
      expect(cache.entries[key]?.lyrics?.manual, isTrue);
    });

    testWidgets('对话框里点「取消」：什么都不变，按钮恢复可点', (tester) async {
      final world = wrongMatch();
      await pumpView(tester,
          lyrics: Lyrics.none,
          online: true,
          overrides: overridesFor(world.service),
          load: world.load);
      await tester.tap(find.byTooltip('换一条'));
      await tester.pumpAndSettle();

      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();

      expect(find.byType(AlertDialog), findsNothing);
      expect(find.text('Hello'), findsOneWidget);
      expect(find.text('歌词来自 Fake'), findsOneWidget);
      expect(world.cache.stores, 1); // 只有自动匹配那一笔
      final button = tester.widget<IconButton>(
          find.widgetWithIcon(IconButton, Icons.swap_horiz));
      expect(button.onPressed, isNotNull);
    });

    testWidgets('选中的那条没取到：提示一声，歌词还是原来那份', (tester) async {
      final cache = MemoryLyricsCache();
      final provider = FakeLyricsProvider(
        (_) async => onlineText(kFakeLrc),
        list: [fakeCandidate('Hello (Live)')],
        onFetch: (_) async => null, // 取不到
      );
      final service = OnlineLyricsService(
          cache: cache, providers: [provider], parse: simpleParse);
      await pumpView(tester,
          lyrics: Lyrics.none,
          online: true,
          overrides: overridesFor(service),
          load: (_) async =>
              (await service.lookup(LyricsQuery.of(fakeTrack()))) ??
              Lyrics.none);
      await tester.tap(find.byTooltip('换一条'));
      await tester.pumpAndSettle();

      await tester.tap(find.text('Hello (Live)'));
      await tester.pumpAndSettle();

      expect(find.text('这条歌词没取到，换一条试试'), findsOneWidget);
      expect(find.text('Hello'), findsOneWidget);
      expect(find.text('歌词来自 Fake'), findsOneWidget);
      await tester.pump(const Duration(seconds: 5));
      await tester.pumpAndSettle();
    });

    // 一个用例只 pump 一次：同一个用例里再 pump 一遍、换掉 override 的闭包，
    // 读到的还是第一遍那个 provider（Riverpod 不会重建它）。

    testWidgets('搜索没问成（断网）：对话框里说一声，不写成「没有」', (tester) async {
      final offline = FakeLyricsProvider(
        (_) async => onlineText(kFakeLrc),
        onSearch: (_) async => throw const SourceHttpException('网络错误'),
      );
      final service = OnlineLyricsService(
          cache: MemoryLyricsCache(), providers: [offline], parse: simpleParse);
      await pumpView(tester,
          lyrics: Lyrics.none,
          online: true,
          overrides: overridesFor(service),
          load: (_) async =>
              (await service.lookup(LyricsQuery.of(fakeTrack()))) ??
              Lyrics.none);
      await tester.tap(find.byTooltip('换一条'));
      await tester.pumpAndSettle();
      expect(find.text('没搜到歌词，稍后再试'), findsOneWidget);
      expect(find.text('没有搜到歌词'), findsNothing); // 没问成不等于没有
      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();
      expect(find.byType(AlertDialog), findsNothing);
    });

    testWidgets('一家都没搜到：对话框里说没搜到', (tester) async {
      final service = OnlineLyricsService(
          cache: MemoryLyricsCache(),
          providers: [FakeLyricsProvider((_) async => null)],
          parse: simpleParse);
      await pumpView(tester,
          lyrics: Lyrics.none,
          online: true,
          overrides: overridesFor(service),
          load: (_) async => Lyrics.none);
      await tester.tap(find.text('选择歌词'));
      await tester.pumpAndSettle();
      expect(find.byType(CircularProgressIndicator), findsNothing);
      expect(find.text('没有搜到歌词'), findsOneWidget);

      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();
      expect(find.byType(AlertDialog), findsNothing);
      expect(find.text('选择歌词'), findsOneWidget); // 空状态还在
    });

    testWidgets('曲目读不出来（刚被移出库之类）：对话框还没起就提示一声', (tester) async {
      final plain = FakeLyricsProvider((_) async => onlineText(kFakeLrc));
      final service = OnlineLyricsService(
          cache: MemoryLyricsCache(), providers: [plain], parse: simpleParse);
      // 页面认的是 t2，库里只有 t1。
      await pumpView(tester,
          lyrics: online,
          online: true,
          trackId: 't2',
          overrides: overridesFor(service));
      await tester.tap(find.byTooltip('换一条'));
      await tester.pumpAndSettle();
      expect(find.byType(AlertDialog), findsNothing);
      expect(find.text('没能搜索歌词，稍后再试'), findsOneWidget);
      await tester.pump(const Duration(seconds: 5));
      await tester.pumpAndSettle();
    });

    testWidgets('还在搜：对话框先弹出来转圈；搜完了列出结果', (tester) async {
      final gate = Completer<List<OnlineLyricsCandidate>>();
      final slow = FakeLyricsProvider(
        (_) async => onlineText(kFakeLrc),
        onSearch: (_) => gate.future,
      );
      final service = OnlineLyricsService(
          cache: MemoryLyricsCache(), providers: [slow], parse: simpleParse);
      await pumpView(tester,
          lyrics: Lyrics.none,
          online: true,
          overrides: overridesFor(service),
          load: (_) async =>
              (await service.lookup(LyricsQuery.of(fakeTrack()))) ??
              Lyrics.none);
      await tester.tap(find.byTooltip('换一条'));
      // 转圈不会停，不能 pumpAndSettle。
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 500));
      expect(find.byType(AlertDialog), findsOneWidget);
      expect(find.byType(CircularProgressIndicator), findsOneWidget);

      gate.complete([fakeCandidate('Hello (Live)')]);
      await tester.pumpAndSettle();
      expect(find.byType(CircularProgressIndicator), findsNothing);
      expect(find.text('Hello (Live)'), findsOneWidget);

      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();
      expect(find.byType(AlertDialog), findsNothing);
    });

    testWidgets('手选的那份在出处栏标「手动选择」', (tester) async {
      const manual = Lyrics(
        source: 'online',
        synced: true,
        lines: [LyricLine(timeMs: 1000, text: 'Hello')],
        provider: 'qq',
        providerName: 'QQ 音乐',
        manual: true,
      );
      await pumpView(tester, lyrics: manual, online: true);
      expect(find.text('歌词来自 QQ 音乐（手动选择）'), findsOneWidget);
      expect(find.byTooltip('换一条'), findsOneWidget);
    });

    // 保存要碰真文件：FakeAsync 里等不到真 IO（design.md §15.7 陷阱 4），
    // 点下去那一段放 runAsync 里跑。**对话框上的按钮也得这么点**：_save 是在
    // runAsync 里起的，它的续体排在真事件循环上，普通的 tap + pumpAndSettle
    // 冲不走它们——按钮看着恢复了，其实还灰着，下一次点下去没反应。
    Future<void> tapForReal(WidgetTester tester, Finder finder,
        {bool Function()? until}) async {
      await tester.runAsync(() async {
        await tester.tap(finder);
        // 有条件就等到它成立（最多 2 秒），没有就干等一小会儿。
        for (var i = 0; i < (until == null ? 30 : 200); i++) {
          await Future<void>.delayed(const Duration(milliseconds: 10));
          if (until != null && until()) break;
        }
        // 条件成立之后还有收尾（提示、重读歌词）：再让一小会儿。
        await Future<void>.delayed(const Duration(milliseconds: 150));
      });
      await tester.pump();
      await tester.pumpAndSettle();
    }

    File sidecarOf(Directory dir) => File(
        '${dir.path}${Platform.pathSeparator}Adele${Platform.pathSeparator}01 Hello.lrc');

    const savedText = '[00:01.00]Hello\n[00:03.00]world\n';

    Future<Directory> musicDir() async {
      final dir = Directory.systemTemp.createTempSync('yx-lyrics-save-');
      Directory('${dir.path}${Platform.pathSeparator}Adele').createSync();
      addTearDown(() => deleteTempDir(dir));
      return dir;
    }

    testWidgets('「保存到歌曲旁边」：写出同名 .lrc，之后当本地歌词读', (tester) async {
      final dir = await musicDir();
      final track = fakeTrack();
      var loads = 0;
      await pumpView(
        tester,
        lyrics: online,
        online: true,
        overrides: [
          libraryRepositoryProvider
              .overrideWithValue(_FakeRepo(track, dir.path)),
        ],
        // 第二次读：歌曲旁边已经有 .lrc 了，lyrics.get 读回来的就是本地那份。
        load: (_) async => ++loads == 1
            ? online
            : const Lyrics(source: 'sidecar', synced: true, lines: [
                LyricLine(timeMs: 1000, text: 'Hello'),
                LyricLine(timeMs: 3000, text: 'world'),
              ]),
      );
      await tapForReal(tester, find.byTooltip('保存到歌曲旁边'),
          until: () => sidecarOf(dir).existsSync());

      expect(sidecarOf(dir).readAsStringSync(), savedText);
      expect(loads, 2);
      expect(find.text('已保存到歌曲旁边'), findsOneWidget);
      // 现在它是本地歌词：出处栏没了。
      expect(find.byTooltip('保存到歌曲旁边'), findsNothing);
      // SnackBar 的自动消失定时器别留给框架报「还有 timer」。
      await tester.pump(const Duration(seconds: 5));
      await tester.pumpAndSettle();
    });

    testWidgets('歌曲旁边已有 .lrc：先问一声，不替换就原样留着', (tester) async {
      final dir = await musicDir();
      sidecarOf(dir).writeAsStringSync('原来那份');
      final track = fakeTrack();
      await pumpView(
        tester,
        lyrics: online,
        online: true,
        overrides: [
          libraryRepositoryProvider
              .overrideWithValue(_FakeRepo(track, dir.path)),
        ],
      );
      await tapForReal(tester, find.byTooltip('保存到歌曲旁边'));
      expect(find.text('覆盖已有的歌词？'), findsOneWidget);

      await tapForReal(tester, find.text('不替换'));
      expect(find.text('覆盖已有的歌词？'), findsNothing);
      expect(sidecarOf(dir).readAsStringSync(), '原来那份');
      expect(find.byType(SnackBar), findsNothing);

      await tapForReal(tester, find.byTooltip('保存到歌曲旁边'));
      expect(find.text('覆盖已有的歌词？'), findsOneWidget);
      await tapForReal(tester, find.text('替换'));
      expect(sidecarOf(dir).readAsStringSync(), savedText);
      await tester.pump(const Duration(seconds: 5));
      await tester.pumpAndSettle();
    });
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

    testWidgets('标题栏上的「桌面歌词」按钮：打开 / 关闭原生的悬浮歌词窗口', (tester) async {
      tester.view.physicalSize = const Size(1200, 800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final host = FakeDesktopHost();
      addTearDown(host.close);
      final player = FakePlayer(paths: (id) => '/music/$id.mp3');
      await tester.pumpWidget(ProviderScope(
        overrides: [
          ...player.overrides,
          desktopHostProvider.overrideWithValue(host),
        ],
        child: const MaterialApp(home: PlayerPage()),
      ));
      await player.service.playQueue(['a']);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      expect(find.byTooltip('桌面歌词'), findsOneWidget);
      expect(find.byIcon(Icons.subtitles_outlined), findsOneWidget);

      await tester.tap(find.byTooltip('桌面歌词'));
      await tester.pump();
      // 打开：config 记下，原生那边显示窗口（没在播带歌词的歌，先不显示内容）。
      expect(host.count('floatingLyricsShow'), 1);
      expect(find.byIcon(Icons.subtitles), findsOneWidget);

      // 开着的时候多一个锁按钮。点一下：推给原生，图标换成「解锁」。
      expect(find.byTooltip('锁定桌面歌词'), findsOneWidget);
      await tester.tap(find.byTooltip('锁定桌面歌词'));
      await tester.pump();
      expect(host.lastArgs('floatingLyricsOptions')!['locked'], isTrue);
      expect(find.byTooltip('解锁桌面歌词'), findsOneWidget);

      // 在那个窗口上双击解锁：按钮跟着变回来。
      host.changeFloatingLyricsOptions(const FloatingLyricsOptions());
      await tester.pump();
      expect(find.byTooltip('锁定桌面歌词'), findsOneWidget);
      expect(find.byTooltip('解锁桌面歌词'), findsNothing);

      await tester.tap(find.byTooltip('桌面歌词'));
      await tester.pump();
      expect(host.count('floatingLyricsHide'), 1);
      expect(find.byIcon(Icons.subtitles_outlined), findsOneWidget);
    });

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
