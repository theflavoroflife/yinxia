// 曲目表的共用件（§7.3 落地注，2026-12-02）。网易云里凡是「一列歌」——歌单、
// 我喜欢的、最近播放、专辑详情——都是同一张表：表头 40 高、13px 次级色；行
// 高 56，序号 / 标题（带 40px 的小封面，正在播的那行序号换成小音柱、标题
// 变主色）/ 艺术家 / 专辑 / 时长 / 末尾一格；鼠标移上去整行浮起一层圆角底色
// （浅色下是白：内容区底色是 #F7F9FC）。这里把表头和行各做成一个 widget，
// 各页只管给数据和行尾放什么。歌曲页自己那张表多一列「格式」、表头可排序，
// 也走这两个 widget。
//
// 窄窗口（< [trackTableMinWidth]，手机竖屏）下同一套数据换紧凑布局（网易云
// 手机端的那一行）：44px 小封面 + 标题 / 一行小字（来源 · 艺术家 · 时长，末尾
// 一格的文字也并进来）+ 行尾按钮；序号、艺术家 / 专辑两列和时长格都不单独
// 占位，表头不画。各页不用自己判断宽度。
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/models/track.dart';
import '../../features/library/data/library_repository.dart';
import '../../playback/player_providers.dart';
import '../theme/theme.dart';
import 'track_cells.dart';
import 'track_cover.dart';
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

/// 紧凑行里小封面的边长。
const _compactCoverSize = 44.0;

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
            cell('标题', TrackSortField.title, flex: 3),
            cell('艺术家', TrackSortField.artist, flex: 2),
            cell('专辑', TrackSortField.album, flex: 2),
            tappable(
              SizedBox(
                width: trackDurationWidth,
                child: label('时长',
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

/// 一行。[index] 是序号（从 0 起）；[subtitle] 是标题下的小字（专辑详情里
/// 特征曲的艺术家）；[tailText] 是时长后面那一格的文字（歌曲页的「格式」、
/// 最近播放的「上次播放」），宽 [tailWidth]；[actions] 是行尾的按钮，各占
/// [trackActionWidth]。点行做什么由 [onTap] 决定。窗口窄于 [trackTableMinWidth]
/// 时是紧凑布局（见文件头）。
class TrackRow extends ConsumerWidget {
  const TrackRow({
    super.key,
    required this.track,
    required this.index,
    required this.onTap,
    this.subtitle,
    this.tailText,
    this.tailWidth = trackActionWidth,
    this.actions = const [],
  });

  final Track track;
  final int index;
  final VoidCallback onTap;
  final String? subtitle;
  final String? tailText;
  final double tailWidth;
  final List<Widget> actions;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final theme = Theme.of(context);
    final colors = YxColors.of(context);
    // 只在「这首是不是当前在播」变了的时候重建（select）。
    final playing = ref.watch(
            nowPlayingProvider.select((v) => v.valueOrNull?.id == track.id)) ==
        true;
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

    // 点得着的壳：两种布局共用。
    Widget shell(Widget child) => Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 3),
          child: Material(
            color: Colors.transparent,
            child: InkWell(
              borderRadius: BorderRadius.circular(8),
              hoverColor: colors.hover,
              highlightColor: colors.hover,
              onTap: onTap,
              child: SizedBox(height: trackRowExtent - 6, child: child),
            ),
          ),
        );

    if (MediaQuery.of(context).size.width < trackTableMinWidth) {
      // 紧凑行：小封面 + 标题 / 一行小字 + 行尾按钮。小字把多列布局里
      // 分开的信息（来源、艺术家、时长、末尾一格）并成一句；专辑名不进
      // 来——多数时候比艺术家还长，一行放不下。
      final caption = [
        source,
        if (subtitle != null) subtitle!,
        track.displayArtist,
        formatDuration(track.durationMs),
        if (tailText != null) tailText!,
      ].where((value) => value.isNotEmpty).join(' · ');
      return shell(Row(
        children: [
          TrackCover(trackId: track.id, size: _compactCoverSize),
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
          for (final action in actions)
            SizedBox(width: trackActionWidth, child: Center(child: action)),
        ],
      ));
    }

    final caption = [source, if (subtitle != null) subtitle!]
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
        SizedBox(
          width: trackIndexWidth,
          child: Center(
            child: playing
                ? const PlayingBars(size: 14)
                : Text('${index + 1}', style: tertiary),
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
            child: Text(formatDuration(track.durationMs), style: tertiary),
          ),
        ),
        if (tailText != null)
          SizedBox(
            width: tailWidth,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 8),
              child: Text(tailText!,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: tertiary),
            ),
          ),
        for (final action in actions)
          SizedBox(width: trackActionWidth, child: Center(child: action)),
      ],
    ));
  }
}

/// 「▶ 播放全部」：主色渐变的药丸按钮（网易云每个歌单头顶那个）。
class PlayAllButton extends StatelessWidget {
  const PlayAllButton({
    super.key,
    required this.onPressed,
    this.label = '播放全部',
  });

  final VoidCallback? onPressed;
  final String label;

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
      label: Text(label),
    );
  }
}

/// 曲目列表页的头部（§7.2「我喜欢的」「最近播放」、歌单详情共用，网易云的
/// 歌单头）：左边一块 160px 的封面，右边标题、一行小字、一排操作。
class TrackListHeader extends StatelessWidget {
  const TrackListHeader({
    super.key,
    required this.title,
    required this.icon,
    required this.meta,
    required this.actions,
    this.cover,
  });

  final String title;

  /// 没有真封面（我喜欢的 / 最近播放 / 歌单）时画在渐变块上的图标。
  final IconData icon;

  /// 标题下面那行小字：「N 首 · 共多久」。
  final String meta;
  final List<Widget> actions;

  /// 有真封面时给路径（歌单封面留以后用）。
  final String? cover;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = YxColors.of(context);
    final wide = MediaQuery.of(context).size.width >= 720;

    final coverWidget = DecoratedBox(
      decoration: BoxDecoration(
        borderRadius: const BorderRadius.all(YxRadii.cover),
        boxShadow: [
          BoxShadow(
              color: Colors.black.withValues(alpha: 0.12),
              blurRadius: 16,
              offset: const Offset(0, 6)),
        ],
      ),
      child: ClipRRect(
        borderRadius: const BorderRadius.all(YxRadii.cover),
        child: cover == null
            ? Container(
                width: 160,
                height: 160,
                decoration: BoxDecoration(gradient: colors.primaryGradient),
                child: Icon(icon, size: 64, color: Colors.white),
              )
            : Image.file(File(cover!),
                width: 160, height: 160, fit: BoxFit.cover),
      ),
    );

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
        // 窄屏宽度不够一排时换行（最近播放的「播放全部」+「清空」在 320 宽
        // 上挤不进一行）。
        if (wide)
          Row(children: actions)
        else
          Wrap(spacing: 12, runSpacing: 8, children: actions),
      ],
    );

    return Padding(
      padding: const EdgeInsets.fromLTRB(28, 20, 28, 12),
      child: wide
          ? Row(crossAxisAlignment: CrossAxisAlignment.center, children: [
              coverWidget,
              const SizedBox(width: 24),
              Expanded(child: info),
            ])
          : Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              coverWidget,
              const SizedBox(width: 24),
              info,
            ]),
    );
  }
}
