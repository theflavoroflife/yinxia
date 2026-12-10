// 曲目表的选中状态和包住它的 SelectableTrackList（ui/common/track_selection.dart）
// 的用例：Ctrl / Shift 多选、右键菜单对整份选中生效、点空白处取消选中、
// ↑ / ↓ 挪光标、Enter 播放、Esc 取消、这几个键什么时候让给壳。
//
// 不碰核心（同 track_table_test）：行只读根目录列表和「当前在播」，都换成
// 固定值。鼠标的单击 / 双击 / 右键本身在 track_table_test 里。
import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'package:yinxia/core/ffi/core_client.dart';
import 'package:yinxia/core/models/library.dart';
import 'package:yinxia/core/models/track.dart';
import 'package:yinxia/features/library/providers.dart';
import 'package:yinxia/ui/common/track_selection.dart';
import 'package:yinxia/ui/common/track_table.dart';
import 'package:yinxia/ui/theme/theme.dart';

import '../../fake_player.dart';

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

/// 第 [i] 首：id 是 `t$i`，标题「[prefix] $i」。
Track _track(String prefix, int i) => Track.fromJson({
      'id': 't$i',
      'rootId': 'r1',
      'title': '$prefix $i',
      'artist': '甲',
      'album': '乙',
      'durationMs': 1000,
      'format': 'flac',
    });

/// 右键菜单里这一行特有的项（歌单详情给的是「从歌单移除」），这里用来
/// 看「菜单对哪些行生效」。
const _probeMenu = [
  PopupMenuItem<String>(value: 'probe', child: Text('探针')),
];

/// 一张包了 [SelectableTrackList] 的曲目表，歌曲页的样子（固定行高的
/// ListView）。[onPlay] 是 Enter；[onExtra] 收右键菜单里行特有的项。
class _Table extends StatefulWidget {
  const _Table({
    this.prefix = '曲',
    required this.count,
    this.onPlay,
    this.onExtra,
  });

  final String prefix;
  final int count;
  final void Function(int index)? onPlay;
  final void Function(String action, List<Track> tracks)? onExtra;

  @override
  State<_Table> createState() => _TableState();
}

class _TableState extends State<_Table> {
  /// 这张表现在列着的曲目（用例里可以删）。
  late final List<Track> items = [
    for (var i = 0; i < widget.count; i++) _track(widget.prefix, i),
  ];

  final scroll = ScrollController();

  void removeAt(int index) => setState(() => items.removeAt(index));

  @override
  void dispose() {
    scroll.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return SelectableTrackList(
      tracks: items,
      onPlay: widget.onPlay ?? (_) {},
      child: ListView.builder(
        controller: scroll,
        itemExtent: trackRowExtent,
        itemCount: items.length,
        itemBuilder: (context, i) => TrackRow(
          track: items[i],
          index: i,
          onTap: () {},
          extraMenuItems: widget.onExtra == null ? const [] : _probeMenu,
          onExtraMenuSelected: widget.onExtra,
        ),
      ),
    );
  }
}

List<Override> _overrides() => [
      coreClientProvider.overrideWithValue(_NoCore()),
      ...fakePlayerOverrides(),
      libraryRootsProvider.overrideWith((ref) async => const [_root]),
    ];

/// 起一张表（1280×720，上面留 40 给「表头」，下面整块是表）。[wrap] 再
/// 包一层（外面放个别的东西、或者换成别的 widget）。
Future<void> pumpHost(
  WidgetTester tester, {
  required Widget Function(Widget table) body,
  int count = 6,
  void Function(int index)? onPlay,
  void Function(String action, List<Track> tracks)? onExtra,
}) async {
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = const Size(1280, 720);
  addTearDown(tester.view.reset);
  await tester.pumpWidget(ProviderScope(
    overrides: _overrides(),
    child: MaterialApp(
      home: Scaffold(
        body: Column(
          children: [
            const SizedBox(height: 40, child: Text('表头')),
            Expanded(
                child: body(
                    _Table(count: count, onPlay: onPlay, onExtra: onExtra))),
          ],
        ),
      ),
    ),
  ));
  // 根目录列表是 FutureProvider：首帧还没到，再送一帧行才建出来。
  await tester.pumpAndSettle();
}

Future<void> pumpTable(
  WidgetTester tester, {
  int count = 6,
  void Function(int index)? onPlay,
  void Function(String action, List<Track> tracks)? onExtra,
}) =>
    pumpHost(tester,
        count: count, onPlay: onPlay, onExtra: onExtra, body: (table) => table);

/// 表上面那块是 y = 40 起的整个剩余窗口。
const _listTop = 40.0;

Finder row(String title) => find.text(title);

Offset centerOf(WidgetTester tester, String title) =>
    tester.getRect(row(title)).center;

/// 鼠标左键点一下，可以按着 Ctrl / Shift。每一下都是新的一根指针。
Future<void> click(
  WidgetTester tester,
  String title, {
  bool control = false,
  bool shift = false,
}) async {
  if (control) await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
  if (shift) await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
  final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
  await mouse.down(centerOf(tester, title));
  await mouse.up();
  if (control) await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
  if (shift) await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
  // 过了双击的判定时间（单击要等到那时才知道不是双击的开头）。
  await tester.pump(const Duration(milliseconds: 400));
}

/// 鼠标右键点一下 [at]。
Future<void> rightClick(WidgetTester tester, Offset at) async {
  final mouse = await tester.createGesture(
      kind: PointerDeviceKind.mouse, buttons: kSecondaryButton);
  await mouse.down(at);
  await mouse.up();
  await tester.pumpAndSettle();
}

/// 按一个键，可以按着 Shift / Ctrl。
Future<void> key(
  WidgetTester tester,
  LogicalKeyboardKey k, {
  bool control = false,
  bool shift = false,
}) async {
  if (control) await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
  if (shift) await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
  await tester.sendKeyEvent(k);
  if (control) await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
  if (shift) await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
  await tester.pump();
}

/// 这一行壳的底色（选中的行常亮，平时透明）。
Color rowBackground(WidgetTester tester, String title) => tester
    .widget<Material>(
        find.ancestor(of: row(title), matching: find.byType(Material)).first)
    .color!;

ProviderContainer selectionContainerOf(WidgetTester tester) =>
    ProviderScope.containerOf(tester.element(find.byType(_Table).first));

TrackSelection selectionOf(WidgetTester tester) =>
    selectionContainerOf(tester).read(trackSelectionProvider);

void main() {
  group('TrackSelectionNotifier（纯逻辑）', () {
    const order = ['a', 'b', 'c', 'd'];
    late TrackSelectionNotifier n;
    late Object me, other;

    setUp(() {
      n = TrackSelectionNotifier();
      me = Object();
      other = Object();
    });

    test('单击：只选这一行，锚点和光标都在它上面', () {
      n.click('b', owner: me, order: order);
      expect(n.state.ids, {'b'});
      expect(n.state.anchor, 'b');
      expect(n.state.cursor, 'b');
      expect(n.state.owner, me);
    });

    test('Ctrl 单击：加一行；去掉的正是光标那一行时挪到剩下的行，都去掉就清空', () {
      n.click('a', owner: me, order: order);
      n.click('c', owner: me, order: order, extend: true);
      expect(n.state.ids, {'a', 'c'});
      // 加进来的那一行是新的锚点和光标。
      expect(n.state.anchor, 'c');
      expect(n.state.cursor, 'c');

      n.click('c', owner: me, order: order, extend: true);
      expect(n.state.ids, {'a'});
      expect(n.state.cursor, 'a');
      expect(n.state.anchor, 'a');

      n.click('a', owner: me, order: order, extend: true);
      expect(n.state.isEmpty, isTrue);
    });

    test('Shift 单击：框出锚点到这一行的一段，往前往后都能框，锚点不动', () {
      n.click('b', owner: me, order: order);
      n.click('d', owner: me, order: order, range: true);
      expect(n.state.ids, {'b', 'c', 'd'});
      expect(n.state.anchor, 'b');
      expect(n.state.cursor, 'd');

      n.click('a', owner: me, order: order, range: true);
      expect(n.state.ids, {'a', 'b'});
      expect(n.state.anchor, 'b');
      expect(n.state.cursor, 'a');
    });

    test('上一份选中是别的表做的（或者没有选中）：Ctrl / Shift 都当成普通单击', () {
      n.click('b', owner: other, order: order);
      n.click('c', owner: me, order: order, extend: true);
      expect(n.state.ids, {'c'});
      expect(n.state.owner, me);

      n.clear();
      n.click('c', owner: me, order: order, range: true);
      expect(n.state.ids, {'c'});
    });

    test('↑ / ↓ 挪光标；按着 Shift 时锚点不动、框到新光标；到了头尾不动', () {
      n.click('b', owner: me, order: order);
      n.move(1, owner: me, order: order);
      expect(n.state.ids, {'c'});
      expect(n.state.anchor, 'c');
      expect(n.state.cursor, 'c');

      n.move(1, owner: me, order: order, extend: true);
      expect(n.state.ids, {'c', 'd'});
      expect(n.state.anchor, 'c');
      expect(n.state.cursor, 'd');

      // 往回框：锚点（c）不动，只框到 a。
      n.move(-3, owner: me, order: order, extend: true);
      expect(n.state.ids, {'a', 'b', 'c'});
      expect(n.state.anchor, 'c');
      expect(n.state.cursor, 'a');

      // 到头了：不动。
      n.move(-1, owner: me, order: order);
      expect(n.state.cursor, 'a');
      expect(n.state.ids, {'a', 'b', 'c'});
    });

    test('一首歌只算「做出选中的那张表」选中的', () {
      n.click('a', owner: me, order: order);
      expect(n.state.has('a', owner: me), isTrue);
      expect(n.state.has('a', owner: other), isFalse);
      expect(n.state.has('a'), isFalse);
      expect(n.state.has('b', owner: me), isFalse);
    });

    test('没有选中、或者选中是别的表的：↑ / ↓ 不动', () {
      n.move(1, owner: me, order: order);
      expect(n.state.isEmpty, isTrue);

      n.click('a', owner: other, order: order);
      n.move(1, owner: me, order: order);
      expect(n.state.cursor, 'a');
      expect(n.state.ids, {'a'});
    });

    test('表里的曲目少了：不在表里的选中去掉，锚点 / 光标挪到剩下的行', () {
      n.click('b', owner: me, order: order);
      n.click('d', owner: me, order: order, range: true);
      n.retain(['a', 'c', 'd'], owner: me);
      expect(n.state.ids, {'c', 'd'});
      expect(n.state.anchor, 'c');
      expect(n.state.cursor, 'd');

      // 一行不剩就清空。
      n.retain(['a'], owner: me);
      expect(n.state.isEmpty, isTrue);

      // 别的表的选中不归它管。
      n.click('a', owner: other, order: order);
      n.retain(['z'], owner: me);
      expect(n.state.ids, {'a'});
    });

    test('清掉选中：带表时只清那张表自己的', () {
      n.click('a', owner: other, order: order);
      n.clear(owner: me);
      expect(n.state.ids, {'a'});
      n.clear();
      expect(n.state.isEmpty, isTrue);
      // 空的时候再清不报错。
      n.clear(owner: me);
    });
  });

  group('包了 SelectableTrackList 的曲目表', () {
    testWidgets('Ctrl + 单击：加选一行，两行都亮；再按 Ctrl 点它就取消', (tester) async {
      await pumpTable(tester);

      await click(tester, '曲 1');
      expect(selectionOf(tester).ids, {'t1'});
      await click(tester, '曲 3', control: true);
      expect(selectionOf(tester).ids, {'t1', 't3'});
      final context = tester.element(row('曲 1'));
      expect(rowBackground(tester, '曲 1'), YxColors.of(context).hover);
      expect(rowBackground(tester, '曲 3'), YxColors.of(context).hover);
      expect(rowBackground(tester, '曲 2'), Colors.transparent);

      await click(tester, '曲 1', control: true);
      expect(selectionOf(tester).ids, {'t3'});
      expect(rowBackground(tester, '曲 1'), Colors.transparent);
      expect(rowBackground(tester, '曲 3'), YxColors.of(context).hover);

      // 普通单击：只留这一行。
      await click(tester, '曲 0');
      expect(selectionOf(tester).ids, {'t0'});
      expect(tester.takeException(), isNull);
    });

    testWidgets('Shift + 单击：框出锚点到这一行的一段', (tester) async {
      await pumpTable(tester);

      await click(tester, '曲 2');
      await click(tester, '曲 4', shift: true);
      expect(selectionOf(tester).ids, {'t2', 't3', 't4'});
      expect(rowBackground(tester, '曲 3'), rowBackground(tester, '曲 2'));

      // 往回框：锚点（曲 2）不动。
      await click(tester, '曲 0', shift: true);
      expect(selectionOf(tester).ids, {'t0', 't1', 't2'});
      expect(selectionOf(tester).cursor, 't0');
      expect(tester.takeException(), isNull);
    });

    testWidgets('右键点在选中的行上：选中不动，菜单对整份选中生效', (tester) async {
      List<Track>? acted;
      await pumpTable(tester, onExtra: (_, tracks) => acted = tracks);

      await click(tester, '曲 1');
      await click(tester, '曲 3', control: true);
      // 点在选中的行（曲 3）上。
      await rightClick(tester, centerOf(tester, '曲 3') - const Offset(120, 0));

      // 两行还都亮着，菜单一如往常开着。
      expect(selectionOf(tester).ids, {'t1', 't3'});
      expect(find.text('探针'), findsOneWidget);
      await tester.tap(find.text('探针'));
      await tester.pumpAndSettle();
      // 交回来的是整份选中，按表里的顺序。
      expect([for (final t in acted!) t.id], ['t1', 't3']);
      expect(selectionOf(tester).ids, {'t1', 't3'});
    });

    testWidgets('右键点在没选中的行上：只选它，菜单只管它', (tester) async {
      List<Track>? acted;
      await pumpTable(tester, onExtra: (_, tracks) => acted = tracks);

      await click(tester, '曲 1');
      await click(tester, '曲 3', control: true);
      await rightClick(tester, centerOf(tester, '曲 0') - const Offset(120, 0));

      expect(selectionOf(tester).ids, {'t0'});
      await tester.tap(find.text('探针'));
      await tester.pumpAndSettle();
      expect([for (final t in acted!) t.id], ['t0']);
    });

    testWidgets('点列表的空白处：取消选中', (tester) async {
      await pumpTable(tester, count: 3);

      await click(tester, '曲 0');
      await click(tester, '曲 2', control: true);
      expect(selectionOf(tester).ids, {'t0', 't2'});

      // 三行只占了上面一百来像素，点下面的空白。
      await clickAt(tester, const Offset(640, 600));
      expect(selectionOf(tester).isEmpty, isTrue);
      expect(rowBackground(tester, '曲 0'), Colors.transparent);
      expect(rowBackground(tester, '曲 2'), Colors.transparent);
    });

    testWidgets('↑ / ↓ 挪光标、Shift + ↓ 框范围、Enter 播放光标那一行、Esc 取消选中',
        (tester) async {
      final played = <int>[];
      await pumpTable(tester, onPlay: played.add);

      await click(tester, '曲 2');
      // 鼠标按过行：键盘归这张表。
      await key(tester, LogicalKeyboardKey.arrowDown);
      expect(selectionOf(tester).ids, {'t3'});
      expect(selectionOf(tester).cursor, 't3');
      await key(tester, LogicalKeyboardKey.arrowDown);
      expect(selectionOf(tester).ids, {'t4'});

      await key(tester, LogicalKeyboardKey.arrowDown, shift: true);
      expect(selectionOf(tester).ids, {'t4', 't5'});
      await key(tester, LogicalKeyboardKey.arrowUp, shift: true);
      expect(selectionOf(tester).ids, {'t4'});

      // 到头 / 到尾：键被表收下，但光标不动。
      await key(tester, LogicalKeyboardKey.arrowUp, shift: true);
      await key(tester, LogicalKeyboardKey.arrowUp, shift: true);
      await key(tester, LogicalKeyboardKey.arrowUp, shift: true);
      expect(selectionOf(tester).cursor, 't1');
      await key(tester, LogicalKeyboardKey.arrowUp);
      expect(selectionOf(tester).cursor, 't0');
      await key(tester, LogicalKeyboardKey.arrowUp);
      expect(selectionOf(tester).cursor, 't0');

      // Enter：播光标那一行（序号是它在表里的位置）。
      expect(played, isEmpty);
      await key(tester, LogicalKeyboardKey.enter);
      expect(played, [0]);
      await key(tester, LogicalKeyboardKey.arrowDown);
      await key(tester, LogicalKeyboardKey.numpadEnter);
      expect(played, [0, 1]);

      // Esc：取消选中。
      await key(tester, LogicalKeyboardKey.escape);
      expect(selectionOf(tester).isEmpty, isTrue);
      expect(rowBackground(tester, '曲 1'), Colors.transparent);
      expect(tester.takeException(), isNull);
    });

    testWidgets('没有选中的行时 ↑ / ↓ / Enter 不归表管，继续冒给外面', (tester) async {
      var bubbled = 0;
      await pumpHost(
        tester,
        // 壳的样子：外面一层快捷键接着表让出来的键。
        body: (table) => CallbackShortcuts(
          bindings: {
            const SingleActivator(LogicalKeyboardKey.arrowDown): () =>
                bubbled++,
            const SingleActivator(LogicalKeyboardKey.enter): () => bubbled++,
          },
          child: Focus(autofocus: true, child: table),
        ),
      );

      // 没点过任何行：键直接冒出去。
      await key(tester, LogicalKeyboardKey.arrowDown);
      await key(tester, LogicalKeyboardKey.enter);
      expect(bubbled, 2);

      // 选中了一行：这两个键归表。
      await click(tester, '曲 1');
      await key(tester, LogicalKeyboardKey.arrowDown);
      expect(bubbled, 2);
      expect(selectionOf(tester).cursor, 't2');
      await key(tester, LogicalKeyboardKey.escape);
      expect(selectionOf(tester).isEmpty, isTrue);

      // 取消选中之后又冒出去（焦点还在表里）。
      await key(tester, LogicalKeyboardKey.arrowDown);
      expect(bubbled, 3);
    });

    testWidgets('光标挪出视口：那一行滚进视口；滚远了的行也滚回去', (tester) async {
      await pumpTable(tester, count: 80);
      final state = tester.state<_TableState>(find.byType(_Table));
      const height = trackRowExtent;

      // 一开始看得见第 0..18 行。从倒数第二个看得见的行往下按三次。
      final lastVisible = ((720 - _listTop) / height).floor() - 1;
      await click(tester, '曲 $lastVisible');
      await key(tester, LogicalKeyboardKey.arrowDown);
      await key(tester, LogicalKeyboardKey.arrowDown);
      await key(tester, LogicalKeyboardKey.arrowDown);
      await tester.pump();
      expect(selectionOf(tester).cursor, 't${lastVisible + 3}');
      // 新的光标行整个在视口里（贴着底边）。
      final bottom = tester.getRect(row('曲 ${lastVisible + 3}')).bottom;
      expect(bottom, lessThanOrEqualTo(720));
      expect(bottom, greaterThan(720 - height));

      // 鼠标滚轮把列表滚远（光标那一行早就不建了），再按 ↑：滚回光标那里。
      state.scroll.jumpTo(state.scroll.position.maxScrollExtent);
      await tester.pump();
      expect(find.text('曲 ${lastVisible + 3}'), findsNothing);
      await key(tester, LogicalKeyboardKey.arrowUp);
      await tester.pump();
      await tester.pump();
      await tester.pump();
      expect(selectionOf(tester).cursor, 't${lastVisible + 2}');
      expect(find.text('曲 ${lastVisible + 2}'), findsOneWidget);
      expect(tester.getRect(row('曲 ${lastVisible + 2}')).top,
          greaterThanOrEqualTo(_listTop));
      expect(tester.getRect(row('曲 ${lastVisible + 2}')).bottom,
          lessThanOrEqualTo(720));
      expect(tester.takeException(), isNull);
    });

    testWidgets('壳里同时有两张表：点了哪张，选中和键盘就归哪张', (tester) async {
      await pumpHost(
        tester,
        count: 3,
        body: (first) => Column(
          children: [
            const Expanded(
              child: _Table(prefix: '乙', count: 3, onPlay: _noop),
            ),
            Expanded(child: first),
          ],
        ),
      );

      // first 是「曲」那张（在下半截），上半截是「乙」那张。两张表列的是
      // 同样几首歌（id 相同）：亮和键盘都只归被点的那张。
      await click(tester, '曲 1');
      expect(selectionOf(tester).ids, {'t1'});
      expect(rowBackground(tester, '曲 1'), isNot(Colors.transparent));
      expect(rowBackground(tester, '乙 1'), Colors.transparent);
      await click(tester, '乙 0');
      expect(selectionOf(tester).ids, {'t0'});
      expect(rowBackground(tester, '乙 0'), isNot(Colors.transparent));
      expect(rowBackground(tester, '曲 0'), Colors.transparent);
      expect(rowBackground(tester, '曲 1'), Colors.transparent);

      // ↑：动的是「乙」那张的光标（到了头不动）。
      await key(tester, LogicalKeyboardKey.arrowUp);
      expect(selectionOf(tester).cursor, 't0');
      await key(tester, LogicalKeyboardKey.arrowDown);
      expect(selectionOf(tester).cursor, 't1');
      expect(rowBackground(tester, '乙 1'), isNot(Colors.transparent));
      expect(rowBackground(tester, '曲 1'), Colors.transparent);
      expect(tester.takeException(), isNull);
    });

    testWidgets('表拆掉时选中跟着清掉；表里的曲目少了，不在表里的选中去掉', (tester) async {
      final shown = ValueNotifier(true);
      addTearDown(shown.dispose);
      await pumpHost(
        tester,
        body: (table) => ValueListenableBuilder<bool>(
          valueListenable: shown,
          builder: (_, on, __) => on ? table : const SizedBox(),
        ),
      );
      final state = tester.state<_TableState>(find.byType(_Table));
      // 表拆了以后没法再从它身上找 provider 容器，先留下。
      final container = selectionContainerOf(tester);

      await click(tester, '曲 1');
      await click(tester, '曲 3', control: true);
      expect(selectionOf(tester).ids, {'t1', 't3'});

      // 删掉第 1 行（曲 1、曲 2 顺位前移）。
      state.removeAt(1);
      await tester.pump();
      expect(selectionOf(tester).ids, {'t3'});

      // 换页：表拆掉，选中清掉。
      shown.value = false;
      await tester.pump();
      expect(find.byType(_Table), findsNothing);
      expect(container.read(trackSelectionProvider).isEmpty, isTrue);
    });
  });
}

void _noop(int _) {}

/// 鼠标左键点一下 [at]（空白处没有行可寻，直接给位置）。
Future<void> clickAt(WidgetTester tester, Offset at) async {
  final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
  await mouse.down(at);
  await mouse.up();
  await tester.pump(const Duration(milliseconds: 400));
}
