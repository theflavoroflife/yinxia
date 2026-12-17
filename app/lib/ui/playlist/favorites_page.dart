// §7.2 的「我喜欢的」页：收藏列表（红心可再点取消）。收藏/歌单的 FFI
// 不发事件（providers.dart 文件头），取消收藏后显式 invalidate。
//
// 2026-12-02 起和网易云的「我喜欢的音乐」一个样子（design.md §7.3 落地注）：
// 头部一块封面 + 标题 + 「▶ 播放全部」，下面是共用的曲目表（track_table.dart）。
// 页面自带头部，壳不再给它加标题。
import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:yinxia/l10n/yx_l10n.dart';

import '../../../playback/player_providers.dart';
import '../common/persistent_scroll.dart';
import '../common/playlist_cover.dart';
import '../common/track_cells.dart';
import '../common/track_selection.dart';
import '../common/track_table.dart';
import '../common/views.dart';
import '../theme/theme.dart';
import '../../../features/playlist/providers.dart';

class FavoritesPage extends ConsumerWidget {
  const FavoritesPage({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final tracks = ref.watch(favoriteTracksProvider);
    return AsyncSectionView(
      async: tracks,
      onRetry: () => ref.invalidate(favoriteTracksProvider),
      data: (context) {
        final items = tracks.requireValue;
        if (items.isEmpty) return const _NoFavoritesView();
        var totalMs = 0;
        for (final t in items) {
          totalMs += t.durationMs;
        }
        return Column(
          children: [
            TrackListHeader(
              title: context.tr('我喜欢的'),
              // 最近收藏的几首的封面拼成头部那块封面（§7.2 落地注「歌单封面」）。
              cover: PlaylistCover(
                  trackIds: [for (final t in items) t.id],
                  icon: Icons.favorite),
              icon: Icons.favorite,
              meta: context.tr('{count} 首 · 共 {duration}', {
                'count': items.length,
                'duration': formatDuration(totalMs),
              }),
              actions: [
                PlayAllButton(
                  // 整个收藏视图入队，从头开始（§6.3）。
                  onPressed: () => unawaited(
                      playTrackList(ref, items, 0, skipUnavailable: true)),
                ),
              ],
            ),
            const TrackTableHeader(actionsWidth: trackActionWidth * 2),
            Expanded(
              // 多选和键盘（common/track_selection.dart）。
              child: PersistentScrollView(
                storageKey: 'favorites',
                trackIds: [for (final t in items) t.id],
                itemExtent: trackRowExtent,
                builder: (context, controller, flushScroll) =>
                    SelectableTrackList(
                  tracks: items,
                  onPlay: (i) {
                    flushScroll();
                    unawaited(playTrackList(ref, items, i));
                  },
                  child: Scrollbar(
                    controller: controller,
                    child: ListView.builder(
                      controller: controller,
                      itemExtent: trackRowExtent,
                      padding: const EdgeInsets.only(bottom: 24),
                      itemCount: items.length,
                      itemBuilder: (context, i) => TrackRow(
                        track: items[i],
                        index: i,
                        // 红心就是「取消收藏」（再点回来就是，不需要确认框）。
                        actions: [
                          FavoriteButton(trackId: items[i].id),
                          TrackRowMenu(track: items[i]),
                        ],
                        // 点行播放：收藏视图顺序入队，从该行开始（§6.3）。
                        onTap: () {
                          flushScroll();
                          unawaited(playTrackList(ref, items, i));
                        },
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ],
        );
      },
    );
  }
}

class _NoFavoritesView extends StatelessWidget {
  const _NoFavoritesView();

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(Icons.favorite_outline,
              size: 56, color: theme.colorScheme.primary),
          const SizedBox(height: 16),
          Text(context.tr('还没有收藏'), style: theme.textTheme.titleMedium),
          const SizedBox(height: 8),
          Text(
            context.tr('在歌曲列表点亮红心，喜欢的歌就会收进这里。'),
            style: theme.textTheme.bodyMedium
                ?.copyWith(color: YxColors.of(context).textSecondary),
          ),
        ],
      ),
    );
  }
}
