// 共用曲目表（ui/common/track_table.dart）的用例。布局：手机宽度下是紧凑行
// （序号 + 标题 + 「艺术家 - 专辑」+ 行尾按钮，不缩略封面）、表头不画、行尾
// 不溢出；宽窗口仍是多列布局。这一行是歌曲 / 我喜欢的 / 最近播放 / 歌单 /
// 专辑 / 艺术家六个页面共用的，各页走真实导航的用例在 app_shell_mobile_test
// （360 宽）和 playlist_pages_test（1280 宽）里。
//
// 鼠标下的点法（2026-12-10，design.md §7.2 落地注）：单击只选中、双击播放、
// 右键在鼠标处弹菜单；手指点一下照旧播放。用例缺省的 tester.tap 是触摸，
// 所以上面三条都用 PointerDeviceKind.mouse 的手势打。
//
// 不碰核心：行只读根目录列表（标题下小字里的来源）和「当前在播」，都换成
// 固定值。右键菜单里的「收藏 / 加入歌单… / 编辑标签…」要核心，这里只验
// 菜单开在哪、有哪些项，「播放」和交回页面的项去了哪里。
import 'package:flutter/gestures.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'package:yinxia/core/core_client.dart';
import 'package:yinxia/core/models/library.dart';
import 'package:yinxia/core/models/track.dart';
import 'package:yinxia/features/library/providers.dart';
import 'package:yinxia/ui/common/track_table.dart';
import 'package:yinxia/ui/common/track_cells.dart';
import 'package:yinxia/ui/common/track_cover.dart';
import 'package:yinxia/ui/theme/theme.dart';

import '../fake_player.dart';

class _NoCore implements CoreClient {
  @override
  dynamic noSuchMethod(Invocation invocation) => throw UnimplementedError();
}

const _root = LibraryRoot(
    id: 'r1',
    path: '',
    enabled: true,
    addedAt: 0,
    trackCount: 1,
    kind: 'local');

final _track = Track.fromJson({
  'id': 'a',
  'rootId': 'r1',
  'title': '夜曲',
  'artist': '周杰伦',
  'album': '十一月的萧邦',
  'durationMs': 226000,
  'format': 'flac',
});

final _trackB = Track.fromJson({
  'id': 'b',
  'rootId': 'r1',
  'title': '晴天',
  'artist': '周杰伦',
  'album': '叶惠美',
  'durationMs': 269000,
  'format': 'flac',
});

List<Override> _overrides() => [
      coreClientProvider.overrideWithValue(_NoCore()),
      ...fakePlayerOverrides(),
      libraryRootsProvider.overrideWith((ref) async => const [_root]),
    ];

/// 右键菜单里这一行特有的项（歌单详情给的是「从歌单移除」）。
const _extraMenu = [
  PopupMenuItem<String>(value: 'remove', child: Text('从歌单移除')),
];

/// 表头 + 一行（行尾两个按钮，和歌单详情的拖拽手柄 + 移除一样宽）。
/// [onTap] 是「播放」；[onExtra] 收右键菜单里行特有的项。
Future<void> pumpTable(
  WidgetTester tester,
  Size size, {
  VoidCallback? onTap,
  TrackExtraMenuHandler? onExtra,
}) async {
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = size;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(ProviderScope(
    overrides: _overrides(),
    child: MaterialApp(
      home: Scaffold(
        body: Column(
          children: [
            const TrackTableHeader(
              tailLabel: '格式',
              tailWidth: 60,
              actionsWidth: trackActionWidth * 2,
            ),
            TrackRow(
              track: _track,
              index: 7,
              tailText: 'FLAC',
              tailWidth: 60,
              actions: [
                const Icon(Icons.drag_handle, size: 18),
                IconButton(
                  icon: const Icon(Icons.close, size: 20),
                  tooltip: '从歌单移除',
                  onPressed: () {},
                ),
              ],
              extraMenuItems: _extraMenu,
              onExtraMenuSelected: onExtra,
              onTap: onTap ?? () {},
            ),
          ],
        ),
      ),
    ),
  ));
  // 根目录列表是 FutureProvider：首帧还没到，再送一帧来源小字才出来。
  await tester.pumpAndSettle();
}

/// 宽窗口里上下两行（a、b），验「选中挪过去」用。
Future<void> pumpTwoRows(WidgetTester tester) async {
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = const Size(1280, 720);
  addTearDown(tester.view.reset);
  await tester.pumpWidget(ProviderScope(
    overrides: _overrides(),
    child: MaterialApp(
      home: Scaffold(
        body: Column(
          children: [
            for (final (i, track) in [_track, _trackB].indexed)
              TrackRow(track: track, index: i, onTap: () {}),
          ],
        ),
      ),
    ),
  ));
  await tester.pumpAndSettle();
}

/// 这一行壳的底色（选中的行常亮，平时透明）。
Color rowBackground(WidgetTester tester, String title) => tester
    .widget<Material>(find
        .ancestor(of: find.text(title), matching: find.byType(Material))
        .first)
    .color!;

/// 鼠标左键点一下 [at]。每一下都是新的一根「指针」：真实使用里每次按下都
/// 是新的 pointer 编号，双击识别器还攥着上一下的擂台，复用同一个手势会撞
/// 上框架的断言（arena.dart 的 `isOpen`）。
Future<void> click(WidgetTester tester, Offset at) async {
  final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
  await mouse.down(at);
  await mouse.up();
}

void main() {
  testWidgets('手机宽度：紧凑行（序号 + 标题 + 「艺术家 - 专辑」+ 行尾按钮），表头不画', (tester) async {
    await pumpTable(tester, const Size(360, 740));

    expect(find.text('夜曲'), findsOneWidget);
    // 左边是序号（在播时换成小音柱），不缩略封面；第二行是「艺术家 - 专辑」，
    // 时长和末尾一格（FLAC）靠右贴在第二行行尾。本机的曲目不带来源标签。
    expect(find.text('8'), findsOneWidget);
    expect(find.text('周杰伦 - 十一月的萧邦'), findsOneWidget);
    expect(find.text('FLAC · 3:46'), findsOneWidget);
    expect(find.textContaining('本机'), findsNothing);
    expect(find.byType(TrackCover), findsNothing);

    // 表头整条不画（widget 还在，大小为零）。
    expect(tester.getSize(find.byType(TrackTableHeader)), Size.zero);
    for (final label in ['标题', '艺术家', '专辑', '时长', '格式']) {
      expect(find.text(label), findsNothing);
    }

    // 行尾两个按钮都在行里、没被挤出屏幕。
    expect(find.byIcon(Icons.drag_handle), findsOneWidget);
    expect(find.byTooltip('从歌单移除'), findsOneWidget);
    expect(tester.getRect(find.byTooltip('从歌单移除')).right,
        lessThanOrEqualTo(360 - 16));
    expect(tester.takeException(), isNull);
  });

  testWidgets('手机最窄（320）：行尾按钮仍在行里，不溢出', (tester) async {
    await pumpTable(tester, const Size(320, 740));

    expect(find.text('夜曲'), findsOneWidget);
    expect(tester.getRect(find.byIcon(Icons.drag_handle)).left,
        greaterThanOrEqualTo(0));
    expect(tester.getRect(find.byTooltip('从歌单移除')).right,
        lessThanOrEqualTo(320 - 16));
    expect(tester.takeException(), isNull);
  });

  testWidgets('宽窗口：多列布局（序号 / 艺术家 / 专辑 / 时长 / 末尾一格）和表头', (tester) async {
    await pumpTable(tester, const Size(1280, 720));

    expect(find.text('夜曲'), findsOneWidget);
    // 宽布局标题下的小字只有来源；其余信息各占一列。
    expect(find.text('本机'), findsOneWidget);
    expect(find.text('8'), findsOneWidget);
    expect(find.text('周杰伦'), findsOneWidget);
    expect(find.text('十一月的萧邦'), findsOneWidget);
    expect(find.text('3:46'), findsOneWidget);
    expect(find.text('FLAC'), findsOneWidget);
    for (final label in ['标题', '艺术家', '专辑', '时长', '格式']) {
      expect(find.text(label), findsOneWidget);
    }
    expect(find.byTooltip('从歌单移除'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  group('鼠标', () {
    testWidgets('单击：只选中（底色常亮），不播放', (tester) async {
      var plays = 0;
      await pumpTable(tester, const Size(1280, 720), onTap: () => plays++);
      final context = tester.element(find.text('夜曲'));

      expect(rowBackground(tester, '夜曲'), Colors.transparent);
      await click(tester, tester.getRect(find.text('夜曲')).center);
      // 过了双击的判定时间（单击要等到那时才知道不是双击的开头）。
      await tester.pump(const Duration(milliseconds: 400));
      await tester.pumpAndSettle();

      expect(plays, 0);
      expect(
        ProviderScope.containerOf(context).read(selectedTrackIdProvider),
        'a',
      );
      expect(rowBackground(tester, '夜曲'), YxColors.of(context).hover);
      expect(tester.takeException(), isNull);
    });

    testWidgets('单击另一行：选中挪过去', (tester) async {
      await pumpTwoRows(tester);
      final context = tester.element(find.text('夜曲'));

      await click(tester, tester.getRect(find.text('夜曲')).center);
      await tester.pump(const Duration(milliseconds: 400));
      await click(tester, tester.getRect(find.text('晴天')).center);
      await tester.pump(const Duration(milliseconds: 400));
      await tester.pumpAndSettle();

      expect(
        ProviderScope.containerOf(context).read(selectedTrackIdProvider),
        'b',
      );
      expect(rowBackground(tester, '夜曲'), Colors.transparent);
      expect(rowBackground(tester, '晴天'), YxColors.of(context).hover);
    });

    testWidgets('双击：播放一次', (tester) async {
      var plays = 0;
      await pumpTable(tester, const Size(1280, 720), onTap: () => plays++);
      final at = tester.getRect(find.text('夜曲')).center;

      await click(tester, at);
      await tester.pump(const Duration(milliseconds: 100));
      await click(tester, at);
      // 双击成立后，等过双击的判定时间也没有迟到的单击。
      await tester.pump(const Duration(milliseconds: 400));
      await tester.pumpAndSettle();

      expect(plays, 1);
      expect(tester.takeException(), isNull);
    });

    testWidgets('双击行内空白区域（不在文字上）：同样触发播放', (tester) async {
      var plays = 0;
      await pumpTable(tester, const Size(1280, 720), onTap: () => plays++);
      final titleRect = tester.getRect(find.text('夜曲'));
      // 标题文字右侧 160px 处：仍在标题列内、但完全没有文字或封面子节点。
      final blankAt = Offset(titleRect.right + 160, titleRect.center.dy);

      await click(tester, blankAt);
      await tester.pump(const Duration(milliseconds: 100));
      await click(tester, blankAt);
      await tester.pump(const Duration(milliseconds: 400));
      await tester.pumpAndSettle();

      expect(plays, 1);
      expect(tester.takeException(), isNull);
    });

    testWidgets('行尾按钮上连点两下：是点按钮，不播放', (tester) async {
      var plays = 0;
      var pressed = 0;
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(1280, 720);
      addTearDown(tester.view.reset);
      await tester.pumpWidget(ProviderScope(
        overrides: _overrides(),
        child: MaterialApp(
          home: Scaffold(
            body: TrackRow(
              track: _track,
              index: 0,
              actions: [
                IconButton(
                  icon: const Icon(Icons.close),
                  onPressed: () => pressed++,
                ),
              ],
              onTap: () => plays++,
            ),
          ),
        ),
      ));
      await tester.pumpAndSettle();
      final at = tester.getRect(find.byIcon(Icons.close)).center;

      await click(tester, at);
      await tester.pump(const Duration(milliseconds: 100));
      await click(tester, at);
      await tester.pump(const Duration(milliseconds: 400));
      await tester.pumpAndSettle();

      expect(plays, 0);
      expect(pressed, 2);
    });

    testWidgets('右键：选中，菜单开在鼠标处；「播放」和行特有的项各归各的', (tester) async {
      var plays = 0;
      String? extra;
      await pumpTable(
        tester,
        const Size(1280, 720),
        onTap: () => plays++,
        onExtra: (action, _) => extra = action,
      );
      // 右键：整个手势按「副键」报。
      final mouse = await tester.createGesture(
        kind: PointerDeviceKind.mouse,
        buttons: kSecondaryButton,
      );
      addTearDown(mouse.removePointer);
      final context = tester.element(find.text('夜曲'));
      final at = tester.getRect(find.text('夜曲')).center - const Offset(120, 0);

      await mouse.down(at);
      await mouse.up();
      await tester.pumpAndSettle();

      expect(
        ProviderScope.containerOf(context).read(selectedTrackIdProvider),
        'a',
      );
      expect(rowBackground(tester, '夜曲'), YxColors.of(context).hover);
      // 本机曲目：有「编辑标签…」，没有缓存那一对。
      for (final label in ['播放', '收藏', '加入歌单…', '编辑标签…', '从歌单移除']) {
        expect(find.text(label), findsOneWidget, reason: label);
      }
      for (final label in ['缓存到本机', '移除离线缓存']) {
        expect(find.text(label), findsNothing, reason: label);
      }
      // 菜单的左上角就是按下鼠标的地方。
      final menu = find
          .ancestor(of: find.text('播放'), matching: find.byType(Material))
          .first;
      expect((tester.getTopLeft(menu) - at).distance, lessThan(0.5));

      await tester.tap(find.text('播放'));
      await tester.pumpAndSettle();
      expect(plays, 1);
      expect(find.text('播放'), findsNothing);

      // 再开一次，选这一行特有的项：原样交回页面，不播放。
      await mouse.down(at);
      await mouse.up();
      await tester.pumpAndSettle();
      await tester.tap(find.text('从歌单移除'));
      await tester.pumpAndSettle();

      expect(plays, 1);
      expect(extra, 'remove');
      expect(tester.takeException(), isNull);
    });
  });

  testWidgets('手指点一下：照旧播放，不留选中', (tester) async {
    var plays = 0;
    await pumpTable(tester, const Size(1280, 720), onTap: () => plays++);
    final context = tester.element(find.text('夜曲'));

    await tester.tap(find.text('夜曲'));
    await tester.pumpAndSettle();

    expect(plays, 1);
    expect(
      ProviderScope.containerOf(context).read(selectedTrackIdProvider),
      isNull,
    );
    expect(rowBackground(tester, '夜曲'), Colors.transparent);
  });

  test('行尾 ⋯ 的菜单项和右键菜单是同一份，只是少「播放」「收藏」两头', () {
    // 不依赖 widget 树：纯函数对着几种曲目状态比一遍。
    List<String?> values(List<PopupMenuEntry<String>> items) => [
          for (final item in items)
            if (item is PopupMenuItem<String>) item.value,
        ];

    final tail = trackMenuItems(remote: false, cached: false);
    expect(values(tail), ['playlist', 'tags', 'transcode']);
    expect(
      values(trackMenuItems(
          remote: false, cached: false, play: true, favorite: true)),
      ['play', 'favorite', ...values(tail)],
    );
    expect(
      values(trackMenuItems(remote: true, cached: false, play: true)),
      ['play', 'playlist', 'cache'],
    );
    expect(
      values(trackMenuItems(remote: true, cached: true, play: true)),
      ['play', 'playlist', 'uncache'],
    );
    expect(
      values(trackMenuItems(
          remote: false, cached: false, play: true, extra: _extraMenu)),
      ['play', ...values(tail), 'remove'],
    );
    // 「收藏」这一项的字随收藏状态换。
    expect(
      (trackMenuItems(remote: false, cached: false, favorite: true)[1]
              as PopupMenuItem<String>)
          .child,
      isA<Text>().having((t) => t.data, 'data', '收藏'),
    );
    expect(
      (trackMenuItems(
              remote: false,
              cached: false,
              favorite: true,
              favored: true)[1] as PopupMenuItem<String>)
          .child,
      isA<Text>().having((t) => t.data, 'data', '取消收藏'),
    );
  });
}
