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

import '../../../features/downloads/aggregator_models.dart';
import '../../../features/downloads/aggregator_providers.dart';
import '../../../features/library/data/library_repository.dart'
    show TrackFilter;
import '../../../features/library/providers.dart'
    show libraryRepositoryProvider;
import '../../../features/playlist/online_favorites.dart';
import '../../../features/playlist/providers.dart';
import '../../../playback/player_providers.dart';
import '../../../playback/player_service.dart'
    show StreamPreviewMeta, StreamQueueItem;
import '../common/persistent_scroll.dart';
import '../common/playlist_cover.dart';
import '../common/track_cells.dart';
import '../common/track_selection.dart';
import '../common/track_table.dart';
import '../common/views.dart';
import '../downloads/online_search_widgets.dart'
    show OnlineSearchCover, OnlineSourceBadge;
import '../theme/theme.dart';

class FavoritesPage extends ConsumerStatefulWidget {
  const FavoritesPage({super.key});

  @override
  ConsumerState<FavoritesPage> createState() => _FavoritesPageState();
}

class _FavoritesPageState extends ConsumerState<FavoritesPage> {
  bool _reconciling = false;

  /// 若先前收藏的在线歌曲后来已经扫描/下载进音乐库，自动合并为音乐库红心并去重。
  Future<void> _reconcileOnlineFavorites(
      List<OnlineFavoriteTrack> onlineFavs) async {
    if (_reconciling || onlineFavs.isEmpty) return;
    _reconciling = true;
    try {
      final library = ref.read(libraryRepositoryProvider);
      final playlists = ref.read(playlistRepositoryProvider);
      final mergedKeys = <String>{};
      var promoted = false;
      for (final fav in onlineFavs) {
        final res = await library.queryTracks(
          filter: TrackFilter(search: fav.title),
          limit: 20,
        );
        final match =
            findMatchingLibraryTrack(fav.toAggregatorTrack(), res.items);
        if (match != null) {
          await playlists.setFavorite(match.id, true);
          mergedKeys.add(fav.uniqueKey);
          promoted = true;
        }
      }
      if (mergedKeys.isNotEmpty) {
        await ref
            .read(onlineFavoritesProvider.notifier)
            .removeByKeys(mergedKeys);
      }
      if (promoted && mounted) {
        ref.invalidate(favoriteIdsProvider);
        ref.invalidate(favoriteTracksProvider);
      }
    } on Object {
      // 忽略静默去重失败，不影响列表正常展示。
    } finally {
      _reconciling = false;
    }
  }

  static String _sourceLabel(BuildContext context, AggregatorSource s) =>
      switch (s) {
        AggregatorSource.qq => 'QQ',
        AggregatorSource.netease => context.tr('网易云'),
        AggregatorSource.kugou => context.tr('酷狗'),
        AggregatorSource.kuwo => context.tr('酷我'),
        AggregatorSource.yinyueku => context.tr('音乐库'),
        AggregatorSource.bilibili => context.tr('B站'),
        AggregatorSource.youtube => 'YouTube',
      };

  Future<void> _playOnline(
    List<OnlineFavoriteTrack> onlineItems,
    int startIndex,
  ) async {
    final client = ref.read(aggregatorClientProvider);
    final relay = ref.read(streamRelayProvider);
    final player = ref.read(playerServiceProvider);
    final queueItems = [
      for (final fav in onlineItems)
        StreamQueueItem(
          id: fav.uniqueKey,
          meta: StreamPreviewMeta(
            title: fav.title,
            artist: fav.artist,
            album: fav.album,
            coverUrl: fav.coverUrl,
            durationMs: fav.durationSec * 1000,
          ),
          resolveUrl: () async {
            final resolved = await client.resolveUrl(fav.toAggregatorTrack());
            if (fav.source == AggregatorSource.youtube) {
              return relay.wrap(resolved.url, useProxy: true, chunked: true);
            }
            if (fav.source == AggregatorSource.bilibili) {
              return relay.wrap(
                resolved.url,
                headers: const {
                  'Referer': 'https://www.bilibili.com/',
                  'User-Agent':
                      'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 '
                          '(KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36',
                },
              );
            }
            return resolved.url;
          },
        ),
    ];
    await player.playStreamQueue(queueItems, startIndex: startIndex);
  }

  @override
  Widget build(BuildContext context) {
    final tracks = ref.watch(favoriteTracksProvider);
    final onlineItems = ref.watch(onlineFavoritesProvider);
    if (onlineItems.isNotEmpty) {
      unawaited(_reconcileOnlineFavorites(onlineItems));
    }
    return AsyncSectionView(
      async: tracks,
      onRetry: () => ref.invalidate(favoriteTracksProvider),
      data: (context) {
        final items = tracks.requireValue;
        final totalCount = items.length + onlineItems.length;
        if (totalCount == 0) return const _NoFavoritesView();
        var totalMs = 0;
        for (final t in items) {
          totalMs += t.durationMs;
        }
        for (final f in onlineItems) {
          totalMs += f.durationSec * 1000;
        }
        final activeStream = ref.watch(playerServiceProvider.select((s) =>
            s.hasStreamQueue && s.streamIndex >= 0
                ? s.streamQueue[s.streamIndex].id
                : null));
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
                'count': totalCount,
                'duration': formatDuration(totalMs),
              }),
              actions: [
                PlayAllButton(
                  onPressed: () {
                    if (items.isNotEmpty) {
                      unawaited(
                          playTrackList(ref, items, 0, skipUnavailable: true));
                    } else if (onlineItems.isNotEmpty) {
                      unawaited(_playOnline(onlineItems, 0));
                    }
                  },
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
                      itemCount: totalCount,
                      itemBuilder: (context, i) {
                        if (i < items.length) {
                          return TrackRow(
                            track: items[i],
                            index: i,
                            actions: [
                              FavoriteButton(trackId: items[i].id),
                              TrackRowMenu(track: items[i]),
                            ],
                            onTap: () {
                              flushScroll();
                              unawaited(playTrackList(ref, items, i));
                            },
                          );
                        }
                        final oi = i - items.length;
                        final fav = onlineItems[oi];
                        final active = fav.uniqueKey == activeStream;
                        final colors = YxColors.of(context);
                        return InkWell(
                          onTap: () => unawaited(_playOnline(onlineItems, oi)),
                          child: Padding(
                            padding: const EdgeInsets.symmetric(horizontal: 16),
                            child: Row(
                              children: [
                                SizedBox(
                                  width: 28,
                                  child: Center(
                                    child: active
                                        ? Icon(Icons.graphic_eq_rounded,
                                            size: 16, color: colors.primary)
                                        : Text(
                                            '${i + 1}',
                                            style: TextStyle(
                                              fontSize: 12,
                                              color: colors.textTertiary,
                                            ),
                                          ),
                                  ),
                                ),
                                const SizedBox(width: 8),
                                OnlineSearchCover(url: fav.coverUrl, size: 38),
                                const SizedBox(width: 12),
                                Expanded(
                                  child: Column(
                                    mainAxisAlignment: MainAxisAlignment.center,
                                    crossAxisAlignment:
                                        CrossAxisAlignment.start,
                                    children: [
                                      Text(
                                        fav.title,
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: TextStyle(
                                          fontSize: 14,
                                          fontWeight: active
                                              ? FontWeight.w600
                                              : FontWeight.w400,
                                          color: active
                                              ? colors.primary
                                              : colors.textPrimary,
                                        ),
                                      ),
                                      const SizedBox(height: 2),
                                      Row(
                                        children: [
                                          OnlineSourceBadge(
                                            label: _sourceLabel(
                                                context, fav.source),
                                          ),
                                          if (fav.artist.isNotEmpty) ...[
                                            const SizedBox(width: 6),
                                            Expanded(
                                              child: Text(
                                                fav.artist,
                                                maxLines: 1,
                                                overflow: TextOverflow.ellipsis,
                                                style: TextStyle(
                                                  fontSize: 12,
                                                  color: colors.textSecondary,
                                                ),
                                              ),
                                            ),
                                          ],
                                        ],
                                      ),
                                    ],
                                  ),
                                ),
                                IconButton(
                                  tooltip: context.tr('取消收藏'),
                                  icon: Icon(
                                    Icons.favorite_rounded,
                                    size: 18,
                                    color: colors.primary,
                                  ),
                                  onPressed: () => unawaited(ref
                                      .read(onlineFavoritesProvider.notifier)
                                      .removeByKey(fav.uniqueKey)),
                                ),
                              ],
                            ),
                          ),
                        );
                      },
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
