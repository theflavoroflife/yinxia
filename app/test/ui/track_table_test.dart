// 共用曲目表（ui/common/track_table.dart）的布局用例：手机宽度下是紧凑行
// （小封面 + 标题 + 一行小字 + 行尾按钮）、表头不画、行尾不溢出；宽窗口仍是
// 多列布局。这一行是歌曲 / 我喜欢的 / 最近播放 / 歌单 / 专辑 / 艺术家六个
// 页面共用的，各页走真实导航的用例在 app_shell_mobile_test（360 宽）和
// playlist_pages_test（1280 宽）里。
//
// 不碰核心：行只读根目录列表（标题下小字里的来源）和「当前在播」，都换成
// 固定值。
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'package:yinxia/core/ffi/core_client.dart';
import 'package:yinxia/core/models/library.dart';
import 'package:yinxia/core/models/track.dart';
import 'package:yinxia/features/library/providers.dart';
import 'package:yinxia/ui/common/track_table.dart';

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

/// 表头 + 一行（行尾两个按钮，和歌单详情的拖拽手柄 + 移除一样宽）。
Future<void> pumpTable(WidgetTester tester, Size size) async {
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = size;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(ProviderScope(
    overrides: [
      coreClientProvider.overrideWithValue(_NoCore()),
      ...fakePlayerOverrides(),
      libraryRootsProvider.overrideWith((ref) async => const [_root]),
    ],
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
              onTap: () {},
            ),
          ],
        ),
      ),
    ),
  ));
  // 根目录列表是 FutureProvider：首帧还没到，再送一帧来源小字才出来。
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('手机宽度：紧凑行（小封面 + 标题 + 一行小字 + 行尾按钮），表头不画', (tester) async {
    await pumpTable(tester, const Size(360, 740));

    expect(find.text('夜曲'), findsOneWidget);
    // 小字把来源、艺术家、时长、末尾一格并成一句；序号、艺术家 / 专辑
    // 两列、时长格都不单独占位。
    expect(find.text('本机 · 周杰伦 · 3:46 · FLAC'), findsOneWidget);
    expect(find.text('8'), findsNothing);
    expect(find.text('周杰伦'), findsNothing);
    expect(find.text('十一月的萧邦'), findsNothing);
    expect(find.text('3:46'), findsNothing);
    expect(find.text('FLAC'), findsNothing);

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
}
