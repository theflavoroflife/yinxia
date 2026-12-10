// 曲目表的选中状态，和包住一张曲目表、让它支持多选和键盘的
// [SelectableTrackList]（design.md §7.2 落地注「键盘和多选」，2026-12-10）。
//
// 选中状态全局只有一份：同一时刻只有一张表里有选中。记三样东西——
// 光标行（cursor：Enter 播放它，↑ / ↓ 从它出发）、锚点行（anchor：按住
// Shift 框范围时不动的那一头）、所有选中的曲目 id。鼠标按在一行上时看
// 按没按 Ctrl / Shift：都没按只选这一行，Ctrl 切换这一行，Shift 选中
// 「锚点到这一行」的一段。
//
// 「选中」只在鼠标下有：手指 / 触控笔点一下照旧直接播放，手机上的操作
// 不变（§13.1）。
import 'dart:async';
import 'dart:ui' show clampDouble;

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/models/track.dart';

/// 一份选中状态。[anchor] / [cursor] 是曲目 id；[ids] 是所有选中的行（锚点
/// 和光标都在里面）。[owner] 是做出这份选中的那张表（[SelectableTrackList]
/// 的 State）：壳里可能同时活着两张表（宽屏的详情页路由压在歌曲页上、手机
/// 上内容区的二级页压在 Tab 内容上），只有它的键盘和清理管这份选中。
class TrackSelection {
  const TrackSelection({
    this.anchor,
    this.cursor,
    this.ids = const {},
    this.owner,
  });

  static const empty = TrackSelection();

  final String? anchor;
  final String? cursor;
  final Set<String> ids;

  /// 做出这份选中的表（没包 [SelectableTrackList] 的行是 null）。
  final Object? owner;

  bool get isEmpty => ids.isEmpty;

  /// [id] 这一行是不是 [owner] 那张表选中的。同时活着的两张表可能列着同一
  /// 首歌（详情页压在歌曲页上），一首歌只在做出选中的那张表里亮。
  bool has(String id, {Object? owner}) =>
      this.owner == owner && ids.contains(id);
}

class TrackSelectionNotifier extends StateNotifier<TrackSelection> {
  TrackSelectionNotifier() : super(TrackSelection.empty);

  /// 鼠标按在 [id] 这一行上（左键、右键一样）。[extend]（按着 Ctrl）切换
  /// 这一行；[range]（按着 Shift）选中「锚点到这一行」的一段；都没有就只选
  /// 这一行。[order] 是这张表里曲目的顺序（范围按它算），行不在任何一张
  /// 包过的表里时是 null，只能单选。
  void click(
    String id, {
    required Object? owner,
    bool extend = false,
    bool range = false,
    List<String>? order,
  }) {
    final s = state;
    // 上一次的选中不是这张表做的（或者没有选中）：切换、框范围都无从
    // 谈起，当成普通单击。
    final same = !s.isEmpty && s.owner == owner;
    if (range && same && order != null) {
      final a = order.indexOf(s.anchor ?? s.cursor!);
      final b = order.indexOf(id);
      if (a >= 0 && b >= 0) {
        state = TrackSelection(
          anchor: order[a],
          cursor: id,
          ids: _range(order, a, b),
          owner: owner,
        );
        return;
      }
    }
    if (extend && same) {
      final ids = {...s.ids};
      String? anchor = s.anchor, cursor = s.cursor;
      if (ids.contains(id)) {
        ids.remove(id);
        // 取消的是光标 / 锚点所在的行：挪到剩下的某一行上；一行不剩就清空。
        cursor = ids.firstOrNull;
        anchor = ids.contains(anchor) ? anchor : cursor;
      } else {
        ids.add(id);
        anchor = id;
        cursor = id;
      }
      state = TrackSelection(
          anchor: anchor, cursor: cursor, ids: ids, owner: owner);
      return;
    }
    state = TrackSelection(anchor: id, cursor: id, ids: {id}, owner: owner);
  }

  /// ↑ / ↓ 把光标挪 [delta] 行（-1 上、+1 下）。[extend] 是按着 Shift：
  /// 锚点不动，选中「锚点到新光标」的一段；否则只选新光标那一行。到了
  /// 头 / 尾不动。
  void move(
    int delta, {
    required Object? owner,
    required List<String> order,
    bool extend = false,
  }) {
    final s = state;
    if (s.owner != owner || s.cursor == null) return;
    final from = order.indexOf(s.cursor!);
    final to = from + delta;
    if (from < 0 || to < 0 || to >= order.length) return;
    final target = order[to];
    final a = extend ? order.indexOf(s.anchor ?? s.cursor!) : -1;
    state = TrackSelection(
      anchor: a >= 0 ? order[a] : target,
      cursor: target,
      ids: a >= 0 ? _range(order, a, to) : {target},
      owner: owner,
    );
  }

  /// 表里的曲目变了（搜索、删掉了几首）：不在 [keep] 里的选中去掉。
  void retain(Iterable<String> keep, {required Object? owner}) {
    final s = state;
    if (s.isEmpty || s.owner != owner) return;
    final kept = s.ids.toSet();
    kept.removeWhere((id) => !keep.contains(id));
    if (kept.length == s.ids.length) return;
    if (kept.isEmpty) {
      state = TrackSelection.empty;
      return;
    }
    state = TrackSelection(
      anchor: kept.contains(s.anchor) ? s.anchor : kept.first,
      cursor: kept.contains(s.cursor) ? s.cursor : kept.first,
      ids: kept,
      owner: owner,
    );
  }

  /// 清掉选中。[owner] 给了时只清它自己做出的选中。
  void clear({Object? owner}) {
    if (state.isEmpty) return;
    if (owner != null && state.owner != owner) return;
    state = TrackSelection.empty;
  }

  /// [a]、[b] 之间（含两头）的那一段。
  static Set<String> _range(List<String> order, int a, int b) {
    final from = a < b ? a : b;
    final to = a < b ? b : a;
    return {for (var i = from; i <= to; i++) order[i]};
  }
}

final trackSelectionProvider =
    StateNotifierProvider<TrackSelectionNotifier, TrackSelection>(
        (ref) => TrackSelectionNotifier());

/// 包住一张曲目表，给它多选和键盘。用共用曲目行的页面都把列表包在这里
/// 面：行从它拿到「这张表里曲目的顺序」（Shift 框范围用）、键盘焦点，和
/// 「这张表是谁」。
///
/// 键盘只在「焦点在这张表里（鼠标按过它的行）并且有选中的行」时才管：
/// ↑ / ↓ 挪光标、Shift + ↑ / ↓ 框范围、Enter 播放光标那一行、Esc 取消
/// 选中。没有选中的行时这几个键不上报，继续冒给壳（↑ / ↓ 照旧是音量，
/// design.md §7.5）。点列表的空白处取消选中。
class SelectableTrackList extends ConsumerStatefulWidget {
  const SelectableTrackList({
    super.key,
    required this.tracks,
    required this.onPlay,
    required this.child,
  });

  /// 这张表里的曲目，按显示顺序。
  final List<Track> tracks;

  /// Enter 播放光标那一行；参数是这一行在 [tracks] 里的位置。
  final void Function(int index) onPlay;

  final Widget child;

  @override
  ConsumerState<SelectableTrackList> createState() =>
      _SelectableTrackListState();
}

class _SelectableTrackListState extends ConsumerState<SelectableTrackList> {
  /// 这张表的键盘焦点。鼠标按在行上时行把焦点要过来（TrackListScope）。
  final _focus = FocusNode(skipTraversal: true);

  /// 拆的时候 ref 不能用了，先留下 notifier（在 initState 里取：拆的时候
  /// 才第一次读 ref 会报「widget 已经拆了」）。
  late final TrackSelectionNotifier _selection;

  /// 上一次 build 时曲目的顺序（判断表里的内容变没变）。
  List<String> _lastOrder = const [];

  /// 建出来的行（曲目 id → 行的 context）。ListView 只建视口附近的那几
  /// 行，光标那一行要从这份名单里找；行在 build 里登记、拆的时候注销。
  final _rows = TrackRowRegistry();

  @override
  void initState() {
    super.initState();
    _selection = ref.read(trackSelectionProvider.notifier);
    _lastOrder = _order;
  }

  @override
  void didUpdateWidget(SelectableTrackList old) {
    super.didUpdateWidget(old);
    final order = _order;
    final same = order.length == _lastOrder.length &&
        !order.indexed.any((e) => _lastOrder[e.$1] != e.$2);
    if (!same) {
      // 表里的曲目变了：不在表里的选中去掉。不在 build 里改 provider，
      // 这一帧结束后再做。
      final owner = this;
      scheduleMicrotask(() {
        if (mounted) _selection.retain(order, owner: owner);
      });
    }
    _lastOrder = order;
  }

  @override
  void dispose() {
    // 这张表没了（换页、从详情页退回来）：它做出的选中一起清掉，不然
    // 回到上一张表时同样的歌还亮着。
    final owner = this;
    // 拆的这一下不能动 provider（别的行还在跟着它），排在微任务里；表
    // 随整棵树一起拆的时候 provider 可能已经没了，先看它还在不在。
    scheduleMicrotask(() {
      if (_selection.mounted) _selection.clear(owner: owner);
    });
    _focus.dispose();
    super.dispose();
  }

  List<String> get _order => [for (final t in widget.tracks) t.id];

  /// 光标在这张表的某一行上（且这张表没被别的表抢走选中）。
  bool _ownsCursor() {
    final s = ref.read(trackSelectionProvider);
    return s.owner == this && s.cursor != null && _indexOf(s.cursor!) >= 0;
  }

  /// 这张表里有选中的行（Esc 用：光标那一行被删掉了也算）。
  bool _ownsSelection() {
    final s = ref.read(trackSelectionProvider);
    return s.owner == this && s.ids.isNotEmpty;
  }

  int _indexOf(String id) => widget.tracks.indexWhere((t) => t.id == id);

  void _move(int delta, {required bool extend}) {
    _selection.move(delta, extend: extend, order: _order, owner: this);
  }

  /// 光标挪到 [id] 这一行：把它整个滚进视口——在视口上面就贴着顶边、在
  /// 下面就贴着底边，已经整个看得见就不动。列表只建视口附近的那几行：
  /// 这一行没建出来（鼠标点完又滚远了再按 ↑ / ↓）就先按估的位置跳过去，
  /// 等它建出来再贴边。
  void _reveal(String id, {int attempts = 4}) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final row = _rows[id];
      if (row != null && _ensureVisible(row)) return;
      // 没建出来：按估的位置跳过去，下一帧再看。估得不准（艺术家详情的
      // 行之间夹着专辑小标题）就再跳一次，最多几次。
      if (attempts > 0 && _jumpNear(id)) _reveal(id, attempts: attempts - 1);
    });
  }

  /// 把 [row] 整个滚进视口。这一行还没量出位置（见 [_laidOut]）时什么
  /// 都不做、回 false。
  bool _ensureVisible(BuildContext row) {
    final box = _laidOut(row);
    final scrollable = Scrollable.maybeOf(row);
    final viewport = scrollable?.context.findRenderObject();
    if (box == null ||
        scrollable == null ||
        viewport is! RenderBox ||
        !viewport.hasSize) {
      return false;
    }
    final above = box.localToGlobal(Offset.zero).dy <
        viewport.localToGlobal(Offset.zero).dy;
    Scrollable.ensureVisible(
      row,
      alignmentPolicy: above
          ? ScrollPositionAlignmentPolicy.keepVisibleAtStart
          : ScrollPositionAlignmentPolicy.keepVisibleAtEnd,
    );
    return true;
  }

  /// [row] 这一行量好的位置；拿不到就是 null。列表只建视口附近的行，但
  /// 鼠标正悬停的那一行例外：InkWell 带着悬停高亮时要列表把它留着
  /// （AutomaticKeepAlive），滚远了它还挂在列表上、却没有位置——算出来
  /// 是 NaN，所以这样的行当它没建出来。
  static RenderBox? _laidOut(BuildContext? row) {
    if (row == null || !row.mounted) return null;
    final box = row.findRenderObject();
    if (box is! RenderBox || !box.attached || !box.hasSize) return null;
    if (!box.localToGlobal(Offset.zero).dx.isFinite) return null;
    return box;
  }

  /// 光标那一行没建出来：拿离它最近的建出来的行当参照，估出它的位置
  /// （同一个列表里行高一样），先把列表跳到它附近。
  bool _jumpNear(String id) {
    if (_indexOf(id) < 0) return false;
    // 离它最近的、有位置的那一行当参照。
    MapEntry<String, BuildContext>? reference;
    RenderBox? box;
    for (final entry in _rows.entries) {
      final candidate = _laidOut(entry.value);
      if (candidate == null) continue;
      if (reference == null ||
          _distance(entry.key, id) < _distance(reference.key, id)) {
        reference = entry;
        box = candidate;
      }
    }
    if (reference == null || box == null) return false;
    final scrollable = Scrollable.maybeOf(reference.value);
    final viewport = scrollable?.context.findRenderObject();
    final position = scrollable?.position;
    if (viewport is! RenderBox ||
        position == null ||
        !position.hasContentDimensions) {
      return false;
    }
    // 参照行顶边在滚动坐标里的位置 + 差的那几行。
    final rowTop = box.localToGlobal(Offset.zero).dy -
        viewport.localToGlobal(Offset.zero).dy +
        position.pixels;
    final estimate =
        rowTop + (_indexOf(id) - _indexOf(reference.key)) * box.size.height;
    position.jumpTo(clampDouble(estimate - position.viewportDimension / 2,
        position.minScrollExtent, position.maxScrollExtent));
    return true;
  }

  /// 两行隔了几行。
  int _distance(String a, String b) {
    final d = _indexOf(a) - _indexOf(b);
    return d < 0 ? -d : d;
  }

  @override
  Widget build(BuildContext context) {
    // [needsCursor]：要光标在表里才管（↑↓ / Enter）；否则只看有没有选中（Esc）。
    _ListKeyIntent key(VoidCallback callback, {bool needsCursor = true}) =>
        _ListKeyIntent(callback, needsCursor ? _ownsCursor : _ownsSelection);

    // 光标挪到这张表的某一行上（↑ / ↓、Shift + 单击）：把那一行滚进视口。
    ref.listen(
        trackSelectionProvider.select((s) => s.owner == this ? s.cursor : null),
        (was, now) {
      if (now != null) _reveal(now);
    });

    return TrackListScope(
      tracks: widget.tracks,
      owner: this,
      focus: _focus,
      rows: _rows,
      child: GestureDetector(
        // 点空白处取消选中。点在行上时行里的识别器排在擂台前面，这里不会
        // 被调到。
        behavior: HitTestBehavior.translucent,
        onTap: () => _selection.clear(),
        child: Actions(
          actions: {_ListKeyIntent: _SelectionAwareAction()},
          child: Shortcuts(
            shortcuts: {
              const SingleActivator(LogicalKeyboardKey.arrowDown):
                  key(() => _move(1, extend: false)),
              const SingleActivator(LogicalKeyboardKey.arrowDown, shift: true):
                  key(() => _move(1, extend: true)),
              const SingleActivator(LogicalKeyboardKey.arrowUp):
                  key(() => _move(-1, extend: false)),
              const SingleActivator(LogicalKeyboardKey.arrowUp, shift: true):
                  key(() => _move(-1, extend: true)),
              const SingleActivator(LogicalKeyboardKey.enter): key(_play),
              const SingleActivator(LogicalKeyboardKey.numpadEnter): key(_play),
              const SingleActivator(LogicalKeyboardKey.escape):
                  key(() => _selection.clear(owner: this), needsCursor: false),
            },
            child: Focus(focusNode: _focus, child: widget.child),
          ),
        ),
      ),
    );
  }

  void _play() {
    final cursor = ref.read(trackSelectionProvider).cursor;
    final index = cursor == null ? -1 : _indexOf(cursor);
    if (index >= 0) widget.onPlay(index);
  }
}

/// 表里的行和 [SelectableTrackList] 之间的那根线：曲目的顺序、这张表是
/// 谁、键盘焦点、建出来的行的名单。行在 build 里登记一次，处理鼠标事件
/// 时从这里取东西。
class TrackListScope extends InheritedWidget {
  const TrackListScope({
    super.key,
    required this.tracks,
    required this.owner,
    required this.focus,
    required TrackRowRegistry rows,
    required super.child,
  }) : _rows = rows;

  static TrackListScope? maybeOf(BuildContext context) =>
      context.getInheritedWidgetOfExactType<TrackListScope>();

  /// 这张表里的曲目，按显示顺序。
  final List<Track> tracks;

  /// [SelectableTrackList] 的 State。
  final Object owner;

  final FocusNode focus;

  final TrackRowRegistry _rows;

  /// 行在 build 里登记：表拿这份名单找光标那一行。歌单里同一首出现两次
  /// 时两行同一个 id，记后登记的那一个。
  void register(String id, BuildContext row) => _rows[id] = row;

  /// 行拆掉（或者被复用去显示另一首）时注销；登记的已经不是这一行就不动。
  void unregister(String id, BuildContext row) => _rows.remove(id, row);

  /// 曲目 id，按显示顺序。
  List<String> get orderedIds => [for (final t in tracks) t.id];

  /// 鼠标按在行上：键盘归这张表。
  void requestFocus() => focus.requestFocus();

  /// 右键的菜单对哪些行生效：这一行在这张表选中的行里，就是整份选中
  /// （按表里的顺序）；否则只有这一行。
  List<Track> menuTracks(WidgetRef ref, Track row) {
    final selection = ref.read(trackSelectionProvider);
    if (!selection.has(row.id, owner: owner)) return [row];
    return [
      for (final t in tracks)
        if (selection.ids.contains(t.id)) t
    ];
  }

  @override
  bool updateShouldNotify(TrackListScope old) =>
      !identical(old.tracks, tracks) || old.owner != owner;
}

/// 建出来的行的名单，[SelectableTrackList] 持有。只给 [TrackListScope] 和
/// 表自己用，别处不要拿来存东西。
class TrackRowRegistry {
  final Map<String, BuildContext> _rows = {};

  bool get isEmpty => _rows.isEmpty;

  Iterable<MapEntry<String, BuildContext>> get entries => _rows.entries;

  BuildContext? operator [](String id) => _rows[id];

  void operator []=(String id, BuildContext row) => _rows[id] = row;

  void remove(String id, BuildContext row) {
    if (_rows[id] == row) _rows.remove(id);
  }
}

/// 这张表里的按键。回调随 intent 带进来；[enabled] 说这张表现在管不管这个键。
class _ListKeyIntent extends Intent {
  const _ListKeyIntent(this.callback, this.enabled);

  final VoidCallback callback;
  final bool Function() enabled;
}

/// 这张表管不着的时候（没有选中的行）回 ignored：按键继续冒给壳，↑ / ↓
/// 照旧是音量（和壳层的 _TypingAwareAction 是同一个办法）。
class _SelectionAwareAction extends Action<_ListKeyIntent> {
  @override
  bool isEnabled(_ListKeyIntent intent) => intent.enabled();

  @override
  Object? invoke(_ListKeyIntent intent) {
    intent.callback();
    return null;
  }
}
