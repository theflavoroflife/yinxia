// §7.2 的艺术家详情页：头图（头像字）+ 曲目列表（按专辑序，专辑名做
// 分组小标题）。从艺术家列表点进来，filter 走 tracks.query 的 artist
// 精确键。
//
// 2026-12-10（§7.3 落地注「窄屏的列表头」）：页头多了「▶ 播放全部」；窄屏
// 的页头换成共用的 TrackListHeader（圆头像 + 名字 + 操作排），AppBar 只留
// 返回，不再重复写艺术家名。
import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:yinxia/l10n/yx_l10n.dart';

import '../../../core/models/library.dart';
import '../../../core/models/track.dart';
import '../../../features/library/providers.dart';
import '../../../playback/player_providers.dart';
import '../common/track_selection.dart';
import '../common/track_table.dart';
import '../common/views.dart';
import '../theme/theme.dart';

class ArtistDetailPage extends ConsumerWidget {
  const ArtistDetailPage({super.key, required this.artist});

  final Artist artist;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final tracks = ref.watch(artistTracksProvider(artist.artist));
    // 窄屏的页头是共用的列表头（名字就在头像旁边），AppBar 不再重复写标题。
    final narrow = MediaQuery.of(context).size.width < trackTableMinWidth;

    return Scaffold(
      appBar: AppBar(
          title: narrow
              ? null
              : Text(
                  artist.artist.isEmpty ? context.tr('未知艺术家') : artist.artist)),
      body: AsyncSectionView(
        async: tracks,
        onRetry: () => ref.invalidate(artistTracksProvider(artist.artist)),
        data: (context) {
          final page = tracks.requireValue;
          // 多选和键盘（common/track_selection.dart）：整个滚动区包在里面，
          // 点到页头的空白处也算取消选中。
          return SelectableTrackList(
            tracks: page.items,
            onPlay: (i) => unawaited(playTrackList(ref, page.items, i)),
            child: CustomScrollView(
              slivers: [
                // 窄屏的页头自带留白，宽屏的在这里给。
                SliverPadding(
                  padding: narrow
                      ? EdgeInsets.zero
                      : const EdgeInsets.fromLTRB(24, 16, 24, 8),
                  sliver: SliverToBoxAdapter(
                      child: _Header(artist: artist, tracks: page.items)),
                ),
                _TrackSliver(tracks: page.items),
              ],
            ),
          );
        },
      ),
    );
  }
}

/// 头部：圆头像 + 名字 + 元信息 + 「播放全部」。桌面是头像 88 + 名字；窄屏
/// 换成共用的列表头（track_table.dart 的 [TrackListHeader]，头像当封面，
/// 2026-12-10 §7.3 落地注「窄屏的列表头」）。
class _Header extends ConsumerWidget {
  const _Header({required this.artist, required this.tracks});

  final Artist artist;

  /// 这位艺术家的全部曲目（「播放全部」用）。
  final List<Track> tracks;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final theme = Theme.of(context);
    final colors = YxColors.of(context);
    final name = artist.artist.isEmpty ? context.tr('未知艺术家') : artist.artist;
    final meta = context.tr(
      '{albums} 张专辑 · {tracks} 首 · 共 {duration}',
      {
        'albums': artist.albumCount,
        'tracks': artist.trackCount,
        'duration': formatDuration(artist.durationMs),
      },
    );
    final playAll = PlayAllButton(
      // 这位艺术家的曲目按页面上的顺序（专辑序）整体入队（§6.3）。
      onPressed: tracks.isEmpty
          ? null
          : () =>
              unawaited(playTrackList(ref, tracks, 0, skipUnavailable: true)),
    );

    if (MediaQuery.of(context).size.width < trackTableMinWidth) {
      return TrackListHeader(
        title: name,
        icon: Icons.person_outline,
        meta: meta,
        actions: [playAll],
        cover: _Avatar(name: name, size: TrackListHeader.narrowCoverSize),
        coverRadius: BorderRadius.circular(TrackListHeader.narrowCoverSize / 2),
      );
    }

    return Row(
      children: [
        _Avatar(name: name, size: 88),
        const SizedBox(width: 24),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(name,
                  style: theme.textTheme.headlineSmall,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis),
              const SizedBox(height: 8),
              Text(
                meta,
                style: theme.textTheme.bodySmall
                    ?.copyWith(color: colors.textSecondary),
              ),
              const SizedBox(height: 18),
              Row(mainAxisSize: MainAxisSize.min, children: [playAll]),
            ],
          ),
        ),
      ],
    );
  }
}

/// 头像：底色圆片 + 名字的第一个字。
class _Avatar extends StatelessWidget {
  const _Avatar({required this.name, required this.size});

  final String name;
  final double size;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return CircleAvatar(
      radius: size / 2,
      backgroundColor: theme.colorScheme.surfaceContainerHighest,
      child: Text(name.characters.first.toUpperCase(),
          style: theme.textTheme.headlineSmall),
    );
  }
}

/// 曲目列表：provider 那边已按 album 升序排好，这里顺着把专辑名当分组
/// 标题插进去（共用的 TrackRow，track_table.dart）。专辑为空（没标签的
/// 那堆）不插标题，避免一个「未知专辑」楔子横在中间。
class _TrackSliver extends ConsumerWidget {
  const _TrackSliver({required this.tracks});

  final List<Track> tracks;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final theme = Theme.of(context);
    return SliverPadding(
      // 行自带 16 的左右留白，这里只补上下的。
      padding: const EdgeInsets.fromLTRB(0, 4, 0, 24),
      sliver: SliverList.builder(
        itemCount: tracks.length,
        itemBuilder: (context, i) {
          final t = tracks[i];
          final previous = i > 0 ? tracks[i - 1] : null;
          final header = previous == null || previous.album != t.album
              ? (t.album.isEmpty
                  ? null
                  : Padding(
                      // 窄屏和行左缘对齐（16）；宽屏行前面是序号 + 小封面，
                      // 从 28 起。
                      padding: EdgeInsets.fromLTRB(
                          MediaQuery.of(context).size.width < trackTableMinWidth
                              ? 16
                              : 28,
                          16,
                          8,
                          4),
                      child: Text(
                        t.album,
                        style: theme.textTheme.labelLarge?.copyWith(
                            color: YxColors.of(context).textSecondary),
                      ),
                    ))
              : null;

          // 点行播放：艺术家详情这个视图顺序入队，从该行开始（§6.3）。
          final row = TrackRow(
            track: t,
            index: i,
            // 窄屏的第二行不重复艺术家名（整页都是这个人）。
            compactArtist: false,
            onTap: () => unawaited(playTrackList(ref, tracks, i)),
          );

          // itemBuilder 只能返回一个 widget：有分组头就把头和行合成 Column。
          return header == null
              ? row
              : Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [header, row],
                );
        },
      ),
    );
  }
}
