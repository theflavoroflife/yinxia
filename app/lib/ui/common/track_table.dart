// 曲目表的共用件（§7.3 落地注，2026-12-02）。网易云里凡是「一列歌」——歌单、
// 我喜欢的、最近播放、专辑详情——都是同一张表：表头 40 高、13px 次级色；行
// 高 56，序号 / 标题（带 40px 的小封面，正在播的那行序号换成小音柱、标题
// 变主色）/ 艺术家 / 专辑 / 时长 / 末尾一格；鼠标移上去整行浮起一层圆角底色
// （浅色下是白：内容区底色是 #F7F9FC）。这里把表头和行各做成一个 widget，
// 各页只管给数据和行尾放什么。歌曲页自己那张表多一列「格式」、表头可排序，
// 也走这两个 widget。
//
// 鼠标下的点法（2026-12-10，§7.2 落地注）：单击选中（底色常亮，和悬停是
// 同一个颜色），双击播放，右键在鼠标处弹菜单（track_cells.dart 的
// showTrackContextMenu）。手指 / 触控笔点一下就播，和以前一样。
//
// 多选和键盘（2026-12-10，§7.2 落地注「键盘和多选」）：Ctrl + 单击切换一行、
// Shift + 单击框出一段、右键点在选中的行上菜单对整份选中生效；↑ / ↓ 挪
// 光标、Enter 播放、Esc 取消选中。这些要列表外面包一层 SelectableTrackList
// （track_selection.dart），行自己只管「被按的那一下」。
//
// 窄窗口（< [trackTableMinWidth]，手机竖屏）下同一套数据换紧凑布局，取的是
// 网易云手机端曲目行的结构（2026-12-10，§7.3 落地注「窄屏的曲目行」）：不缩略
// 封面，左边序号（正在播的换成小音柱），右边两行字——标题（远程音乐源上的
// 曲子后面挂来源标签）、下面「艺术家 - 专辑」；时长和末尾那一格的文字靠右贴
// 在第二行行尾，行尾按钮照旧。表头不画，各页不用自己判断宽度。
//
// `TrackListHeader` 的封面格子里画的是 `playlist_cover.dart` 的东西：歌单、
// 「我喜欢的」是头几首封面的拼图，其余是渐变块 + 图标。

import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart' show HardwareKeyboard;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:yinxia/l10n/yx_l10n.dart';

import '../../core/models/track.dart';
import '../../features/library/data/library_repository.dart';
import '../../playback/player_providers.dart';
import '../theme/theme.dart';
import 'playlist_cover.dart';
import 'track_cells.dart';
import 'track_cover.dart';
import 'track_selection.dart';
import 'views.dart';

/// 各列的宽度（表头和行共用，不然对不齐）。
const trackIndexWidth = 48.0;
const trackDurationWidth = 64.0;

/// 行尾一个按钮占的宽度。
const trackActionWidth = 40.0;

/// 行高（ListView 的 itemExtent）。
const trackRowExtent = 56.0;

/// 曲目表（表头 + 多列的行）的最小窗口宽度，按窗口宽度算（和壳的分档、
/// 歌曲页的排序菜单同一把尺）。更窄时 [TrackRow] 换紧凑布局、
/// [TrackTableHeader] 不画：多列在 360 宽上每列只剩几十像素，行尾还会溢出。
const trackTableMinWidth = 720.0;

/// 紧凑行里序号那一格的宽度。
const _compactIndexWidth = 40.0;

/// 表头。[sort] / [onSort] 给了就是可排序的（歌曲页）；[tailLabel] 是时长
/// 后面那一格的标题（歌曲页的「格式」、最近播放的「播放时间」）；
/// [actionsWidth] 是行尾按钮区总宽，表头空着占位。
class TrackTableHeader extends StatelessWidget {
  const TrackTableHeader({
    super.key,
    this.sort,
    this.onSort,
    this.tailLabel,
    this.tailWidth = trackActionWidth,
    this.actionsWidth = 0,
  });

  final TrackSort? sort;
  final ValueChanged<TrackSortField>? onSort;
  final String? tailLabel;
  final double tailWidth;
  final double actionsWidth;

  @override
  Widget build(BuildContext context) {
    // 窄窗口没有列可对齐（行是紧凑布局），表头整条不画。
    if (MediaQuery.of(context).size.width < trackTableMinWidth) {
      return const SizedBox.shrink();
    }
    final colors = YxColors.of(context);
    final base = Theme.of(context)
        .textTheme
        .bodyMedium
        ?.copyWith(color: colors.textSecondary);

    Widget label(String text, {bool active = false, Widget? arrow}) => Padding(
          padding: const EdgeInsets.symmetric(horizontal: 8),
          child: Row(
            children: [
              Expanded(
                child: Text(
                  text,
                  style: active
                      ? base?.copyWith(
                          color: colors.primary, fontWeight: FontWeight.w500)
                      : base,
                ),
              ),
              if (arrow != null) ...[const SizedBox(width: 4), arrow],
            ],
          ),
        );

    Widget? arrowFor(TrackSortField field) => sort?.field == field
        ? Icon(sort!.descending ? Icons.arrow_downward : Icons.arrow_upward,
            size: 14, color: colors.primary)
        : null;

    Widget tappable(Widget child, TrackSortField field) => onSort == null
        ? child
        : InkWell(
            borderRadius: BorderRadius.circular(6),
            hoverColor: colors.fill,
            highlightColor: colors.fill,
            onTap: () => onSort!(field),
            child: child,
          );

    Widget cell(String text, TrackSortField field, {int flex = 1}) => Expanded(
          flex: flex,
          child: tappable(
              label(text, active: sort?.field == field, arrow: arrowFor(field)),
              field),
        );

    final tail = tailLabel == null
        ? const SizedBox.shrink()
        : SizedBox(
            width: tailWidth,
            child: label(tailLabel!),
          );

    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16),
      child: SizedBox(
        height: 40,
        child: Row(
          children: [
            const SizedBox(width: trackIndexWidth),
            cell(context.tr('标题'), TrackSortField.title, flex: 3),
            cell(context.tr('艺术家'), TrackSortField.artist, flex: 2),
            cell(context.tr('专辑'), TrackSortField.album, flex: 2),
            tappable(
              SizedBox(
                width: trackDurationWidth,
                child: label(context.tr('时长'),
                    active: sort?.field == TrackSortField.durationMs,
                    arrow: arrowFor(TrackSortField.durationMs)),
              ),
              TrackSortField.durationMs,
            ),
            tail,
            SizedBox(width: actionsWidth),
          ],
        ),
      ),
    );
  }
}

/// 选中的光标行（曲目 id）：鼠标单击 / 右键点到的那一行，多选时是最后
/// 点到的那一行（Enter 播放它）。整份选中在 track_selection.dart 的
/// [trackSelectionProvider] 里；只有鼠标才有「选中」，触屏点了就播。
final selectedTrackIdProvider = Provider<String?>(
    (ref) => ref.watch(trackSelectionProvider.select((s) => s.cursor)));

/// 一行。[index] 是序号（从 0 起）；[subtitle] 是标题下的小字（专辑详情里
/// 特征曲的艺术家）；[tailText] 是时长后面那一格的文字（歌曲页的「格式」、
/// 最近播放的「上次播放」），宽 [tailWidth]；[actions] 是行尾的按钮，各占
/// [trackActionWidth]。
///
/// 点行做什么按输入设备分（§7.2 落地注「单击选中 / 双击播放 / 右键菜单」）：
/// 鼠标单击只选中（[trackSelectionProvider]），双击调 [onTap]（各页都是从
/// 这首开始播放），右键选中并在鼠标处弹菜单（[showTrackContextMenu]）；
/// 手指 / 触控笔点一下就调 [onTap]。按着 Ctrl 单击切换这一行、按着 Shift
/// 单击框出一段（§7.2 落地注「键盘和多选」；范围要列表外面包了
/// [SelectableTrackList] 才算得出来）。右键菜单里这一行特有的项走
/// [extraMenuItems] / [onExtraMenuSelected]。窗口窄于 [trackTableMinWidth]
/// 时是紧凑布局（见文件头）。
///
/// 紧凑行的第二行缺省写「艺术家 - 专辑」，给了 [subtitle] 就整行换成它。
/// 同一页里某一半是多余的可以关掉（[compactArtist] / [compactAlbum]：专辑
/// 详情不重复专辑名、艺术家详情不重复艺术家），宽布局不受影响。
class TrackRow extends ConsumerStatefulWidget {
  const TrackRow({
    super.key,
    required this.track,
    required this.index,
    required this.onTap,
    this.subtitle,
    this.tailText,
    this.tailWidth = trackActionWidth,
    this.actions = const [],
    this.extraMenuItems = const [],
    this.onExtraMenuSelected,
    this.compactArtist = true,
    this.compactAlbum = true,
  });

  final Track track;
  final int index;

  /// 鼠标双击、手指 / 触控笔单击时做什么。
  final VoidCallback onTap;
  final String? subtitle;
  final String? tailText;
  final double tailWidth;
  final List<Widget> actions;
  final bool compactArtist;
  final bool compactAlbum;

  /// 右键菜单里这一行特有的项，排在共用项后面（歌单详情的「从歌单移除」）。
  final List<PopupMenuEntry<String>> extraMenuItems;

  /// [extraMenuItems] 里选了哪一项。多选时右键点在选中的行上，这一项对
  /// 整份选中生效，选中的那些行随第二个参数交回来（歌单详情一次移除几条）。
  final TrackExtraMenuHandler? onExtraMenuSelected;

  @override
  ConsumerState<TrackRow> createState() => _TrackRowState();
}

class _TrackRowState extends ConsumerState<TrackRow> {
  /// 刚才那一下按下用的是什么。InkWell 先报 onTapUp 再调 onTap，中间不会
  /// 重建；调完 onTap 清掉——键盘触发没有 onTapUp，照「不是鼠标」算。
  PointerDeviceKind? _tapKind;

  /// 手指 / 触控笔点一下就播；鼠标单击只选中（选中是 Listener 在按下时
  /// 做的），双击才播。
  void _handleTap() {
    final kind = _tapKind;
    _tapKind = null;
    if (kind == PointerDeviceKind.mouse) return;
    widget.onTap();
  }

  /// 鼠标在「内容区」上次左键按下的时间与位置：用 Listener 直接判双击，
  /// 不再往 GestureArena 里放 DoubleTapGestureRecognizer——之前嵌套在
  /// InkWell 里的 DoubleTapGestureRecognizer 在行被卸载时 dispose/release
  /// 会触发 GestureArena.sweep，把胜利判给外层已 detach 的 InkWell，导致
  /// getTransformTo / sendSemanticsEvent 空指针崩溃（2026-12-31 崩溃日志）。
  Duration? _lastContentClickAt;
  Offset? _lastContentClickPos;

  void _onContentPointerDown(PointerDownEvent event) {
    if (event.kind != PointerDeviceKind.mouse) return;
    if (event.buttons & kPrimaryButton == 0) return;
    final now = event.timeStamp;
    final prevAt = _lastContentClickAt;
    final prevPos = _lastContentClickPos;
    final isDouble = prevAt != null &&
        prevPos != null &&
        now >= prevAt &&
        now - prevAt <= kDoubleTapTimeout &&
        (event.position - prevPos).distance <= kDoubleTapSlop;
    if (isDouble) {
      _lastContentClickAt = null;
      _lastContentClickPos = null;
      widget.onTap();
    } else {
      _lastContentClickAt = now;
      _lastContentClickPos = event.position;
    }
  }

  /// 这一行所在的表（没包 SelectableTrackList 时是 null，只能单选）。表
  /// 靠「建出来的行」这份名单找光标那一行、把它滚进视口，所以 build 里
  /// 登记一次；列表里删了一首、这一行被复用去显示另一首时换掉登记。
  TrackListScope? _scope;
  String? _registeredId;

  void _register(TrackListScope? scope) {
    final id = widget.track.id;
    if (scope == _scope && id == _registeredId) return;
    _lastContentClickAt = null;
    _lastContentClickPos = null;
    final previous = _registeredId;
    if (previous != null) _scope?.unregister(previous, context);
    _scope = scope;
    _registeredId = id;
    scope?.register(id, context);
  }

  @override
  void dispose() {
    final previous = _registeredId;
    if (previous != null) _scope?.unregister(previous, context);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final track = widget.track;
    final theme = Theme.of(context);
    final colors = YxColors.of(context);
    // 只在「这首是不是当前在播」变了的时候重建（select）。
    final playing = ref.watch(
            nowPlayingProvider.select((v) => v.valueOrNull?.id == track.id)) ==
        true;
    // 行所在的那张表（没包 SelectableTrackList 时是 null，只能单选）。
    final scope = TrackListScope.maybeOf(context);
    _register(scope);
    // 选中的行常亮：同样用 select，换选中行时只有前后两行重建。只认这张
    // 表自己做出的选中（同时活着的两张表可能列着同一首歌）。
    final selected = ref.watch(trackSelectionProvider
        .select((s) => s.has(track.id, owner: scope?.owner)));
    final source = trackSourceCaption(ref, track);
    final titleStyle = theme.textTheme.bodyLarge?.copyWith(
      color: playing ? colors.primary : null,
      fontWeight: playing ? FontWeight.w500 : FontWeight.w400,
    );
    final secondary =
        theme.textTheme.bodyMedium?.copyWith(color: colors.textSecondary);
    final tertiary =
        theme.textTheme.bodyMedium?.copyWith(color: colors.textTertiary);
    final captionStyle =
        theme.textTheme.bodySmall?.copyWith(color: colors.textSecondary);
    final tailStyle =
        theme.textTheme.bodySmall?.copyWith(color: colors.textTertiary);
    final radius = BorderRadius.circular(8);

    // 双击播放只盖「内容」这一段，不含行尾按钮：对着红心 / ⋯ 连点两下是
    // 在点按钮，不该把歌唱起来。behavior 必须 opaque：Row 里大量列宽是空白，
    // 默认 deferToChild 会导致双击落在文字右侧空白处时完全不触发播放。
    // 用 Listener 自己判双击而不走 GestureDetector(onDoubleTap)，避免行卸载时
    // GestureArena sweep 回调已 detach 的 InkWell（空指针崩溃）。
    Widget doubleTapArea(Widget child) => Listener(
          behavior: HitTestBehavior.opaque,
          onPointerDown: _onContentPointerDown,
          child: child,
        );

    // 点得着的壳：两种布局共用。
    Widget shell(Widget child) => Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 3),
          child: Material(
            // 选中的行底色常亮，和鼠标悬停是同一个颜色；鼠标挪走也留着。
            color: selected ? colors.hover : Colors.transparent,
            borderRadius: radius,
            child: Listener(
              // 鼠标一按下就选中：左键、右键都算，落在行尾按钮上也一样。
              // 不经过手势识别器，单击 / 双击 / 长按都先看到「这行被点住
              // 了」。中键不算。
              onPointerDown: (event) {
                if (event.kind != PointerDeviceKind.mouse) return;
                if (event.buttons & (kPrimaryButton | kSecondaryButton) == 0) {
                  return;
                }
                final selection = ref.read(trackSelectionProvider.notifier);
                // 右键点在已经选中的行上：选中不动，菜单对整份选中生效。
                final secondary = event.buttons & kSecondaryButton != 0;
                if (!secondary ||
                    !ref
                        .read(trackSelectionProvider)
                        .has(track.id, owner: scope?.owner)) {
                  final pressed = HardwareKeyboard.instance;
                  selection.click(
                    track.id,
                    extend: pressed.isControlPressed || pressed.isMetaPressed,
                    range: pressed.isShiftPressed,
                    order: scope?.orderedIds,
                    owner: scope?.owner,
                  );
                }
                // 键盘归这张表：之后的 ↑ / ↓ / Enter 作用在它上面。
                scope?.requestFocus();
              },
              child: InkWell(
                borderRadius: radius,
                hoverColor: colors.hover,
                highlightColor: colors.hover,
                onTapUp: (details) => _tapKind = details.kind,
                onTap: _handleTap,
                onSecondaryTapUp: (details) => showTrackContextMenu(
                  context,
                  ref,
                  // 这一行在选中的行里：菜单对整份选中生效；否则只对它自己。
                  tracks: scope?.menuTracks(ref, track) ?? [track],
                  position: details.globalPosition,
                  onPlay: widget.onTap,
                  extra: widget.extraMenuItems,
                  onExtra: widget.onExtraMenuSelected,
                ),
                child: SizedBox(height: trackRowExtent - 6, child: child),
              ),
            ),
          ),
        );

    if (MediaQuery.of(context).size.width < trackTableMinWidth) {
      // 紧凑行（文件头）。来源标签只给远程音乐源上的曲子：手机上的库多数
      // 全是本机的，每行都挂一个「本机」是噪音。
      final (:name, :remote, :cached) = trackSource(ref, track, watch: true);
      final tags = [
        if (remote && name.isNotEmpty) name,
        if (remote && cached) context.tr('已缓存'),
      ];
      final line2 = widget.subtitle ??
          [
            if (widget.compactArtist) track.displayArtist,
            if (widget.compactAlbum) track.album,
          ].where((value) => value.isNotEmpty).join(' - ');
      final tail = [
        widget.tailText,
        formatDuration(track.durationMs),
      ].where((value) => value != null && value.isNotEmpty).join(' · ');
      return shell(Row(
        children: [
          Expanded(
            child: doubleTapArea(Row(
              children: [
                SizedBox(
                  width: _compactIndexWidth,
                  child: Center(
                    child: playing
                        ? const PlayingBars(size: 14)
                        : Text('${widget.index + 1}', style: tertiary),
                  ),
                ),
                Expanded(
                  child: Column(
                    mainAxisAlignment: MainAxisAlignment.center,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          // Flexible 而不是 Expanded：标题只占需要的宽度，
                          // 标签紧跟在后面；放不下时标题先省略。
                          Flexible(
                            child: Text(
                              track.title,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: titleStyle,
                            ),
                          ),
                          for (final tag in tags) ...[
                            const SizedBox(width: 6),
                            _SourceTag(tag),
                          ],
                        ],
                      ),
                      Row(
                        children: [
                          Expanded(
                            child: Text(
                              line2,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: captionStyle,
                            ),
                          ),
                          if (tail.isNotEmpty) ...[
                            const SizedBox(width: 8),
                            Text(tail, style: tailStyle),
                          ],
                        ],
                      ),
                    ],
                  ),
                ),
              ],
            )),
          ),
          for (final action in widget.actions)
            SizedBox(width: trackActionWidth, child: Center(child: action)),
        ],
      ));
    }

    final caption = [source, if (widget.subtitle != null) widget.subtitle!]
        .where((value) => value.isNotEmpty)
        .join(' · ');

    Widget cell(String text, {int flex = 1}) => Expanded(
          flex: flex,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 8),
            child: Text(text,
                maxLines: 1, overflow: TextOverflow.ellipsis, style: secondary),
          ),
        );

    return shell(Row(
      children: [
        Expanded(
          child: doubleTapArea(Row(
            children: [
              SizedBox(
                width: trackIndexWidth,
                child: Center(
                  child: playing
                      ? const PlayingBars(size: 14)
                      : Text('${widget.index + 1}', style: tertiary),
                ),
              ),
              Expanded(
                flex: 3,
                child: Row(
                  children: [
                    const SizedBox(width: 8),
                    TrackCover(trackId: track.id, size: 40),
                    const SizedBox(width: 12),
                    Expanded(
                      child: Column(
                        mainAxisAlignment: MainAxisAlignment.center,
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            track.title,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: titleStyle,
                          ),
                          if (caption.isNotEmpty)
                            Text(
                              caption,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: captionStyle,
                            ),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
              cell(track.displayArtist, flex: 2),
              cell(track.album, flex: 2),
              SizedBox(
                width: trackDurationWidth,
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 8),
                  child:
                      Text(formatDuration(track.durationMs), style: tertiary),
                ),
              ),
              if (widget.tailText != null)
                SizedBox(
                  width: widget.tailWidth,
                  child: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 8),
                    child: Text(widget.tailText!,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: tertiary),
                  ),
                ),
            ],
          )),
        ),
        for (final action in widget.actions)
          SizedBox(width: trackActionWidth, child: Center(child: action)),
      ],
    ));
  }
}

/// 紧凑行标题后面的来源小标签（「Google Drive」「已缓存」）：细边框的小字，
/// 第三级颜色，不抢标题。
class _SourceTag extends StatelessWidget {
  const _SourceTag(this.label);

  final String label;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = YxColors.of(context);
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 1),
      decoration: BoxDecoration(
        border: Border.all(color: colors.divider),
        borderRadius: BorderRadius.circular(3),
      ),
      child: Text(
        label,
        style: theme.textTheme.labelSmall?.copyWith(color: colors.textTertiary),
      ),
    );
  }
}

/// 「▶ 播放全部」：主色渐变的药丸按钮（网易云每个歌单头顶那个）。
class PlayAllButton extends StatelessWidget {
  const PlayAllButton({
    super.key,
    required this.onPressed,
    this.label,
  });

  final VoidCallback? onPressed;
  final String? label;

  @override
  Widget build(BuildContext context) {
    final colors = YxColors.of(context);
    final theme = Theme.of(context);
    return FilledButton.icon(
      onPressed: onPressed,
      style: ButtonStyle(
        backgroundColor: WidgetStateProperty.resolveWith((s) =>
            s.contains(WidgetState.disabled)
                ? colors.textTertiary
                : colors.primary),
        overlayColor:
            WidgetStatePropertyAll(colors.onPrimary.withValues(alpha: 0.12)),
        padding:
            const WidgetStatePropertyAll(EdgeInsets.symmetric(horizontal: 20)),
        minimumSize: const WidgetStatePropertyAll(Size(110, 36)),
        shape: const WidgetStatePropertyAll(StadiumBorder()),
        textStyle: WidgetStatePropertyAll(
            theme.textTheme.labelLarge?.copyWith(fontWeight: FontWeight.w600)),
      ),
      icon: const Icon(Icons.play_arrow, size: 20),
      label: Text(label ?? context.tr('播放全部')),
    );
  }
}

/// 曲目列表页的头部（§7.2「我喜欢的」「最近播放」、歌单详情共用，网易云的
/// 歌单头）：左边一块 160px 的封面，右边标题、一行小字、一排操作。
///
/// 窄屏（< [trackTableMinWidth]，2026-12-10 §7.3 落地注「窄屏的列表头」）改
/// 横排：封面缩到 [narrowCoverSize] 缩在左边，右边名字 + 小字，操作排在下面
/// 另起一行。之前是 160 的封面居中、名字和操作竖着排在下面，头部要占掉
/// 半屏。
class TrackListHeader extends StatelessWidget {
  const TrackListHeader({
    super.key,
    required this.title,
    required this.icon,
    required this.meta,
    required this.actions,
    this.cover,
    this.coverRadius,
  });

  final String title;

  /// 不给 [cover] 时（最近播放）画在渐变块上的图标。
  final IconData icon;

  /// 标题下面那行小字：「N 首 · 共多久」。
  final String meta;
  final List<Widget> actions;

  /// 封面格子里画的东西：歌单、「我喜欢的」给 `PlaylistCover`（头几首的封面
  /// 拼图，没有封面时它自己退回渐变块）；不给就是渐变块 + [icon]。窄屏下
  /// 整块等比缩到 [narrowCoverSize]。
  final Widget? cover;

  /// 封面的圆角，宽窄两种布局共用。缺省 [YxRadii.cover]；艺术家详情的
  /// 头像给圆形。
  final BorderRadius? coverRadius;

  /// 窄屏里封面的边长。
  static const double narrowCoverSize = 108;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = YxColors.of(context);
    final wide = MediaQuery.of(context).size.width >= trackTableMinWidth;
    final radius = coverRadius ?? const BorderRadius.all(YxRadii.cover);

    final coverWidget = DecoratedBox(
      decoration: BoxDecoration(
        borderRadius: radius,
        boxShadow: [
          BoxShadow(
              color: Colors.black.withValues(alpha: 0.12),
              blurRadius: 16,
              offset: const Offset(0, 6)),
        ],
      ),
      child: ClipRRect(
        borderRadius: radius,
        child: cover ?? CoverPlaceholder(icon: icon),
      ),
    );

    if (!wide) {
      return Padding(
        padding: const EdgeInsets.fromLTRB(16, 12, 16, 12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              crossAxisAlignment: CrossAxisAlignment.center,
              children: [
                SizedBox.square(
                  dimension: narrowCoverSize,
                  // 封面是按 160 画的（拼图的格子按边长算），整张等比缩到 108。
                  child: FittedBox(child: coverWidget),
                ),
                const SizedBox(width: 16),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(title,
                          style: theme.textTheme.titleLarge,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis),
                      const SizedBox(height: 6),
                      Text(meta,
                          style: theme.textTheme.bodySmall
                              ?.copyWith(color: colors.textSecondary)),
                    ],
                  ),
                ),
              ],
            ),
            if (actions.isNotEmpty) ...[
              const SizedBox(height: 12),
              // 宽度不够一排时换行（最近播放的「播放全部」+「清空」）。
              Wrap(spacing: 12, runSpacing: 8, children: actions),
            ],
          ],
        ),
      );
    }

    final info = Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(title,
            style: theme.textTheme.titleLarge,
            maxLines: 2,
            overflow: TextOverflow.ellipsis),
        const SizedBox(height: 10),
        Text(meta,
            style: theme.textTheme.bodySmall
                ?.copyWith(color: colors.textSecondary)),
        const SizedBox(height: 18),
        Row(children: actions),
      ],
    );

    return Padding(
      padding: const EdgeInsets.fromLTRB(28, 20, 28, 12),
      child: Row(crossAxisAlignment: CrossAxisAlignment.center, children: [
        coverWidget,
        const SizedBox(width: 24),
        Expanded(child: info),
      ]),
    );
  }
}
