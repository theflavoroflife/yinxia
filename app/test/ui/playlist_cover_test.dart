// 歌单封面（ui/common/playlist_cover.dart）的用例：挑哪几张、各占哪一格是纯
// 函数；拼图 widget 不碰核心——封面路径用 provider 覆盖成固定值。对着真核心
// 和真的封面文件的那一条在 playlist_pages_test（「歌单头是歌单里头几首封面
// 的拼图」）。
import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'package:yinxia/ui/common/playlist_cover.dart';
import 'package:yinxia/ui/common/track_cover.dart';
import 'package:yinxia/ui/common/track_table.dart';

/// [covers] 是「曲目 id → 封面路径」，没列出来的曲目等于没有封面。
Future<void> pumpCover(
  WidgetTester tester,
  Widget cover, {
  Map<String, String?> covers = const {},
}) async {
  await tester.pumpWidget(ProviderScope(
    overrides: [
      trackCoverPathProvider.overrideWith((ref, id) async => covers[id]),
    ],
    child: MaterialApp(home: Scaffold(body: Center(child: cover))),
  ));
  await tester.pumpAndSettle();
}

/// 拼图里第 [index] 格相对封面左上角的位置。
Rect tileRect(WidgetTester tester, int index) {
  final origin = tester.getTopLeft(find.byType(PlaylistCover));
  final tile = find
      .descendant(of: find.byType(PlaylistCover), matching: find.byType(Image))
      .at(index);
  return tester.getRect(tile).shift(-origin);
}

void main() {
  group('pickCollageCovers', () {
    test('去掉没有封面的，按出现顺序取，最多四张', () {
      expect(pickCollageCovers([null, 'a', null, 'b', 'c', null, 'd', 'e']),
          ['a', 'b', 'c', 'd']);
    });

    test('同一张封面只取一次', () {
      expect(pickCollageCovers(['a', 'a', 'b', 'a', 'c', 'b', 'a']),
          ['a', 'b', 'c']);
      expect(pickCollageCovers(['a', 'a', 'a', 'a']), ['a']);
    });

    test('一张都没有（空歌单、都没有封面）是空列表', () {
      expect(pickCollageCovers([]), isEmpty);
      expect(pickCollageCovers([null, null]), isEmpty);
    });
  });

  group('collageLayout', () {
    const size = 160.0;
    const half = 80.0;

    test('一张铺满', () {
      expect(collageLayout(1, size), [const Rect.fromLTWH(0, 0, size, size)]);
    });

    test('两张左右各半', () {
      expect(collageLayout(2, size), const [
        Rect.fromLTWH(0, 0, half, size),
        Rect.fromLTWH(half, 0, half, size),
      ]);
    });

    test('三张：左边一张高的，右边上下两张', () {
      expect(collageLayout(3, size), const [
        Rect.fromLTWH(0, 0, half, size),
        Rect.fromLTWH(half, 0, half, half),
        Rect.fromLTWH(half, half, half, half),
      ]);
    });

    test('四张四宫格', () {
      expect(collageLayout(4, size), const [
        Rect.fromLTWH(0, 0, half, half),
        Rect.fromLTWH(half, 0, half, half),
        Rect.fromLTWH(0, half, half, half),
        Rect.fromLTWH(half, half, half, half),
      ]);
    });

    test('不管几张都正好铺满、互不重叠', () {
      for (var tiles = 1; tiles <= 4; tiles++) {
        final rects = collageLayout(tiles, size);
        expect(rects, hasLength(tiles));
        final area =
            rects.fold<double>(0, (sum, r) => sum + r.width * r.height);
        expect(area, size * size, reason: '$tiles 张');
        for (final r in rects) {
          expect(
              r.left >= 0 && r.top >= 0 && r.right <= size && r.bottom <= size,
              isTrue,
              reason: '$tiles 张：$r 超出封面');
        }
        for (var i = 0; i < rects.length; i++) {
          for (var j = i + 1; j < rects.length; j++) {
            expect(rects[i].overlaps(rects[j]), isFalse,
                reason: '$tiles 张：第 $i 格和第 $j 格');
          }
        }
      }
    });
  });

  group('PlaylistCover', () {
    testWidgets('四张不同的封面拼成四宫格，不再画渐变块上的图标', (tester) async {
      await pumpCover(
        tester,
        const PlaylistCover(
            trackIds: ['a', 'b', 'c', 'd'], icon: Icons.queue_music),
        covers: {'a': 'c1', 'b': 'c2', 'c': 'c3', 'd': 'c4'},
      );

      expect(find.byType(CoverCollage), findsOneWidget);
      expect(find.byType(CoverPlaceholder), findsNothing);
      expect(find.byIcon(Icons.queue_music), findsNothing);
      expect(
          find.descendant(
              of: find.byType(PlaylistCover), matching: find.byType(Image)),
          findsNWidgets(4));
      expect(tester.getSize(find.byType(PlaylistCover)), const Size(160, 160));
      expect(tileRect(tester, 0), const Rect.fromLTWH(0, 0, 80, 80));
      expect(tileRect(tester, 1), const Rect.fromLTWH(80, 0, 80, 80));
      expect(tileRect(tester, 2), const Rect.fromLTWH(0, 80, 80, 80));
      expect(tileRect(tester, 3), const Rect.fromLTWH(80, 80, 80, 80));
    });

    testWidgets('跳过没有封面的歌；同一张专辑的几首只画一格', (tester) async {
      await pumpCover(
        tester,
        const PlaylistCover(
            trackIds: ['x', 'a', 'y', 'b'], icon: Icons.queue_music),
        covers: {'a': 'same', 'b': 'same'},
      );

      final images = find.descendant(
          of: find.byType(PlaylistCover), matching: find.byType(Image));
      expect(images, findsOneWidget);
      expect(tileRect(tester, 0), const Rect.fromLTWH(0, 0, 160, 160));
    });

    testWidgets('只看歌单开头 16 首：之后的歌有封面也不算', (tester) async {
      final ids = [for (var i = 0; i < kCollageScanLimit + 4; i++) 't$i'];
      await pumpCover(
        tester,
        PlaylistCover(trackIds: ids, icon: Icons.queue_music),
        covers: {for (final id in ids.skip(kCollageScanLimit)) id: 'late'},
      );

      expect(find.byType(CoverCollage), findsNothing);
    });

    testWidgets('一张封面都没有：渐变块 + 图标（和原来一样）', (tester) async {
      await pumpCover(
        tester,
        const PlaylistCover(trackIds: ['a', 'b'], icon: Icons.favorite),
      );

      expect(find.byType(CoverPlaceholder), findsOneWidget);
      expect(find.byIcon(Icons.favorite), findsOneWidget);
      expect(
          find.descendant(
              of: find.byType(PlaylistCover), matching: find.byType(Image)),
          findsNothing);
      expect(tester.getSize(find.byType(PlaylistCover)), const Size(160, 160));
    });

    testWidgets('头几首还没查完时先画占位，查完再换成拼图', (tester) async {
      final pending = Completer<String?>();
      await tester.pumpWidget(ProviderScope(
        overrides: [
          trackCoverPathProvider.overrideWith((ref, id) => pending.future),
        ],
        child: const MaterialApp(
          home: Scaffold(
            body: Center(
              child: PlaylistCover(trackIds: ['a'], icon: Icons.queue_music),
            ),
          ),
        ),
      ));
      await tester.pump();
      expect(find.byType(CoverPlaceholder), findsOneWidget);
      expect(find.byType(CoverCollage), findsNothing);

      pending.complete('c');
      await tester.pumpAndSettle();
      expect(find.byType(CoverPlaceholder), findsNothing);
      expect(find.byType(CoverCollage), findsOneWidget);
    });

    testWidgets('仅本机的歌单：小锁画在封面右下角', (tester) async {
      await pumpCover(
        tester,
        const PlaylistCover(
            trackIds: ['a'], icon: Icons.phonelink_lock_outlined, locked: true),
        covers: {'a': 'c'},
      );

      final lock = find.descendant(
          of: find.byType(CoverCollage),
          matching: find.byIcon(Icons.phonelink_lock_outlined));
      expect(lock, findsOneWidget);
      final cover = tester.getRect(find.byType(CoverCollage));
      final centre = tester.getRect(lock).center;
      // 圆片 28 大、离角 6：图标在圆片正中，所以离两条边各 20。
      expect(cover.right - centre.dx, 20);
      expect(cover.bottom - centre.dy, 20);
    });

    testWidgets('TrackListHeader 不给封面时画渐变块；给了就画给它的', (tester) async {
      // 这一条不看封面路径，只看头部画了什么，不用 provider 覆盖。
      await tester.pumpWidget(const MaterialApp(
        home: Scaffold(
          body: TrackListHeader(
            title: '最近播放',
            icon: Icons.history,
            meta: '3 首',
            actions: [],
          ),
        ),
      ));
      await tester.pump();
      expect(find.byType(CoverPlaceholder), findsOneWidget);
      expect(find.byIcon(Icons.history), findsOneWidget);

      await tester.pumpWidget(const MaterialApp(
        home: Scaffold(
          body: TrackListHeader(
            title: '夜跑',
            icon: Icons.queue_music,
            meta: '3 首',
            actions: [],
            cover: SizedBox(key: ValueKey('cover'), width: 160, height: 160),
          ),
        ),
      ));
      await tester.pump();
      expect(find.byType(CoverPlaceholder), findsNothing);
      expect(find.byKey(const ValueKey('cover')), findsOneWidget);
      expect(tester.getSize(find.byKey(const ValueKey('cover'))),
          const Size(160, 160));
    });
  });
}
