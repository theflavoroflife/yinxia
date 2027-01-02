// 发现页「热门榜单」与「每日推荐」详情页（PC / 手机共用）。
library;

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:yinxia/l10n/yx_l10n.dart';

import '../../core/models/track.dart';
import '../../features/discover/data/discover_charts.dart';
import '../../features/discover/data/local_daily_recommend.dart';
import '../../features/downloads/aggregator_models.dart';
import '../../features/downloads/aggregator_providers.dart';
import '../../features/downloads/qq_music_providers.dart'
    show qqMusicHttpTransportProvider;
import '../../features/library/data/library_repository.dart' show TrackFilter;
import '../../features/library/providers.dart';
import '../../features/playback/providers.dart' show playbackRepositoryProvider;
import '../../features/playlist/providers.dart';
import '../../playback/player_providers.dart';
import '../../playback/player_service.dart'
    show StreamPreviewMeta, StreamQueueItem;
import '../common/track_table.dart';
import '../downloads/online_search_widgets.dart';
import '../theme/theme.dart';

/// 榜单标题本地化文案（使用字面量 tr 调用满足 l10n 静态扫描）。
String discoverChartTitle(BuildContext context, String chartId) =>
    switch (chartId) {
      '3778678' => context.tr('热歌榜'),
      '3779629' => context.tr('新歌榜'),
      '19723756' => context.tr('飙升榜'),
      '2884035' => context.tr('原创榜'),
      _ => context.tr('热歌榜'),
    };

/// 榜单副标题本地化文案。
String discoverChartSubtitle(BuildContext context, String chartId) =>
    switch (chartId) {
      '3778678' => context.tr('华语流行热度风向标'),
      '3779629' => context.tr('近期上线新歌精选'),
      '19723756' => context.tr('热度上升最快单曲'),
      '2884035' => context.tr('独立音乐与原创佳作'),
      _ => context.tr('华语流行热度风向标'),
    };

/// 公开中文榜单详情页：展示榜单曲目并支持一键「播放全部」或点播单曲。
class ChartDetailPage extends ConsumerStatefulWidget {
  const ChartDetailPage({super.key, required this.chart});

  final DiscoverChart chart;

  @override
  ConsumerState<ChartDetailPage> createState() => _ChartDetailPageState();
}

class _ChartDetailPageState extends ConsumerState<ChartDetailPage> {
  late Future<List<AggregatorTrack>> _future;

  @override
  void initState() {
    super.initState();
    _future = _load();
  }

  Future<List<AggregatorTrack>> _load() {
    final http = ref.read(qqMusicHttpTransportProvider);
    return fetchDiscoverChartTracks(http.get, widget.chart.id);
  }

  Future<void> _play(List<AggregatorTrack> tracks, int startIndex) async {
    if (tracks.isEmpty) return;
    final client = ref.read(aggregatorClientProvider);
    final player = ref.read(playerServiceProvider);
    final session = ref.read(aggregatorSearchSessionProvider);
    final queueItems = [
      for (final item in tracks)
        StreamQueueItem(
          id: item.uniqueKey,
          meta: StreamPreviewMeta(
            title: item.title,
            artist: item.artist,
            album: item.album,
            coverUrl: item.coverUrl,
            durationMs: item.durationSec * 1000,
          ),
          resolveUrl: () async {
            final cached = session.resolvedCache[item.uniqueKey];
            if (cached != null) return cached.url;
            final res = await client.resolveUrl(item);
            session.resolvedCache[item.uniqueKey] = res;
            return res.url;
          },
        ),
    ];
    try {
      await player.playStreamQueue(queueItems, startIndex: startIndex);
    } on Object catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text(e.toString())));
    }
  }

  @override
  Widget build(BuildContext context) {
    final colors = YxColors.of(context);
    final activeStreamKey = ref.watch(
      playerServiceProvider.select((s) {
        if (!s.hasStreamQueue) return null;
        final i = s.streamIndex;
        if (i < 0 || i >= s.streamQueue.length) return null;
        return s.streamQueue[i].id;
      }),
    );

    return Scaffold(
      appBar: AppBar(title: Text(discoverChartTitle(context, widget.chart.id))),
      body: FutureBuilder<List<AggregatorTrack>>(
        future: _future,
        builder: (context, snap) {
          if (snap.connectionState == ConnectionState.waiting) {
            return const Center(child: CircularProgressIndicator());
          }
          if (snap.hasError) {
            return OnlineSearchEmptyView(
              icon: Icons.error_outline_rounded,
              message: '${snap.error}',
            );
          }
          final tracks = snap.data ?? const [];
          if (tracks.isEmpty) {
            return OnlineSearchEmptyView(
              icon: Icons.queue_music_rounded,
              message: context.tr('暂未获取到榜单曲目，请稍后重试'),
            );
          }
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(20, 12, 20, 8),
                child: Row(
                  children: [
                    Expanded(
                      child: Text(
                        discoverChartSubtitle(context, widget.chart.id),
                        style: Theme.of(context)
                            .textTheme
                            .bodyMedium
                            ?.copyWith(color: colors.textSecondary),
                      ),
                    ),
                    FilledButton.icon(
                      onPressed: () => _play(tracks, 0),
                      icon: const Icon(Icons.play_arrow_rounded, size: 18),
                      label: Text(context.tr('播放全部')),
                    ),
                  ],
                ),
              ),
              const Divider(height: 1),
              Expanded(
                child: ListView.separated(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                  itemCount: tracks.length,
                  separatorBuilder: (_, __) => Divider(
                    height: 1,
                    indent: 78,
                    color: colors.divider.withValues(alpha: 0.5),
                  ),
                  itemBuilder: (context, index) {
                    final t = tracks[index];
                    return OnlineSearchTrackRow(
                      index: index,
                      track: t,
                      sourceLabel: context.tr('网易云'),
                      active: t.uniqueKey == activeStreamKey,
                      busy: false,
                      status: null,
                      progress: null,
                      playTooltip: context.tr('试听'),
                      downloadTooltip: context.tr('下载'),
                      onPlay: () => _play(tracks, index),
                      onDownload: () {},
                    );
                  },
                ),
              ),
            ],
          );
        },
      ),
    );
  }
}

/// 纯本地个性化「每日推荐」详情页（默认排除休眠的群晖 NAS 曲目）。
class DailyRecommendPage extends ConsumerWidget {
  const DailyRecommendPage({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final colors = YxColors.of(context);
    final favIds =
        ref.watch(favoriteIdsProvider).valueOrNull ?? const <String>{};

    return Scaffold(
      appBar: AppBar(title: Text(context.tr('每日推荐'))),
      body: FutureBuilder<(List<Track>, Set<String>)>(
        future: () async {
          final page = await ref.read(libraryRepositoryProvider).queryTracks(
                filter: const TrackFilter(sourceKind: '!synology'),
                limit: 2000,
              );
          var recentIds = const <String>{};
          try {
            final hist =
                await ref.read(playbackRepositoryProvider).history(limit: 40);
            recentIds = {
              for (final h in hist)
                if (h.trackId != null) h.trackId!,
            };
          } on Object {
            // 历史查询失败不阻塞推荐展示。
          }
          return (page.items, recentIds);
        }(),
        builder: (context, snap) {
          if (snap.connectionState == ConnectionState.waiting) {
            return const Center(child: CircularProgressIndicator());
          }
          final (all, recentIds) =
              snap.data ?? (const <Track>[], const <String>{});
          final picks = buildLocalDailyRecommendations(
            library: all,
            favoriteIds: favIds,
            recentTrackIds: recentIds,
            limit: 25,
          );
          if (picks.isEmpty) {
            return Center(
              child: Text(
                context.tr('曲库里还没有可推荐的歌曲'),
                style: TextStyle(color: colors.textSecondary),
              ),
            );
          }
          final ids = [for (final t in picks) t.id];
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(20, 12, 20, 8),
                child: Row(
                  children: [
                    Expanded(
                      child: Text(
                        context.tr('根据你的红心收藏与听歌记录生成，每天自动换新'),
                        style: Theme.of(context)
                            .textTheme
                            .bodyMedium
                            ?.copyWith(color: colors.textSecondary),
                      ),
                    ),
                    FilledButton.icon(
                      onPressed: () => ref
                          .read(playerServiceProvider)
                          .playQueue(ids, startIndex: 0),
                      icon: const Icon(Icons.play_arrow_rounded, size: 18),
                      label: Text(context.tr('播放全部')),
                    ),
                  ],
                ),
              ),
              const Divider(height: 1),
              Expanded(
                child: ListView.builder(
                  itemCount: picks.length,
                  itemBuilder: (context, i) => TrackRow(
                    track: picks[i],
                    index: i,
                    onTap: () => ref
                        .read(playerServiceProvider)
                        .playQueue(ids, startIndex: i),
                  ),
                ),
              ),
            ],
          );
        },
      ),
    );
  }
}
