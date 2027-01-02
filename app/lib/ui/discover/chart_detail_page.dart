// 发现页「热门榜单」与「每日推荐」详情页（PC / 手机共用）。
// 视觉遵循 Apple HIG 与网易云桌面端层次：氛围渐变大头图 + 封面圆角卡 + 主色「播放全部」胶囊。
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

/// 榜单 / 每日推荐的统一编辑风配色（Apple Music Top Charts 风格：克制、有层次、不刺眼）。
class EditorialPalette {
  const EditorialPalette({
    required this.start,
    required this.end,
    required this.icon,
    required this.watermark,
  });

  final Color start;
  final Color end;
  final IconData icon;
  final String watermark;
}

EditorialPalette discoverDailyPalette(int dayOfMonth) => EditorialPalette(
      start: const Color(0xFFD93644),
      end: const Color(0xFF7D1F33),
      icon: Icons.favorite_rounded,
      watermark: '$dayOfMonth',
    );

EditorialPalette discoverChartPalette(String chartId) => switch (chartId) {
      '3778678' => const EditorialPalette(
          start: Color(0xFFC93C32),
          end: Color(0xFF5D1D24),
          icon: Icons.local_fire_department_rounded,
          watermark: 'HOT',
        ),
      '3779629' => const EditorialPalette(
          start: Color(0xFF2855A6),
          end: Color(0xFF15294F),
          icon: Icons.new_releases_rounded,
          watermark: 'NEW',
        ),
      '19723756' => const EditorialPalette(
          start: Color(0xFF177A6C),
          end: Color(0xFF0E3E44),
          icon: Icons.trending_up_rounded,
          watermark: 'UP',
        ),
      '2884035' => const EditorialPalette(
          start: Color(0xFF6B42A1),
          end: Color(0xFF2F1D52),
          icon: Icons.auto_awesome_rounded,
          watermark: 'INDIE',
        ),
      _ => const EditorialPalette(
          start: Color(0xFF3A4252),
          end: Color(0xFF1C2029),
          icon: Icons.queue_music_rounded,
          watermark: 'TOP',
        ),
    };

/// 榜单 / 每日推荐封面方块（纯排版编辑风：柔和渐变 + 细高光边 + 干净文字，不堆图标）。
class EditorialArtwork extends StatelessWidget {
  const EditorialArtwork({
    super.key,
    required this.palette,
    required this.size,
    this.label = '',
    this.radius = 12,
  });

  final EditorialPalette palette;
  final double size;
  final String label;
  final double radius;

  @override
  Widget build(BuildContext context) {
    final isNumeric = int.tryParse(palette.watermark) != null;
    return Container(
      width: size,
      height: size,
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(radius),
        gradient: LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: [palette.start, palette.end],
        ),
        border: Border.all(
          color: Colors.white.withValues(alpha: 0.14),
          width: 0.75,
        ),
      ),
      child: Stack(
        children: [
          Positioned(
            right: isNumeric ? -2 : -6,
            bottom: isNumeric ? -8 : -2,
            child: Text(
              palette.watermark,
              style: TextStyle(
                fontSize: isNumeric ? size * 0.54 : size * 0.24,
                fontWeight: FontWeight.w800,
                letterSpacing: isNumeric ? -2 : 0.8,
                height: 1,
                color: Colors.white.withValues(alpha: 0.16),
              ),
            ),
          ),
          if (label.isNotEmpty)
            Positioned(
              left: size * 0.11,
              top: size * 0.12,
              right: size * 0.11,
              child: Text(
                label,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: size * 0.155,
                  fontWeight: FontWeight.w700,
                  letterSpacing: -0.2,
                  height: 1.2,
                  color: Colors.white.withValues(alpha: 0.96),
                ),
              ),
            ),
        ],
      ),
    );
  }
}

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

/// 详情页顶部氛围大头图（PC 与手机自适应尺寸）。
class _EditorialHeroHeader extends StatelessWidget {
  const _EditorialHeroHeader({
    required this.palette,
    required this.title,
    required this.subtitle,
    required this.count,
    required this.onPlayAll,
  });

  final EditorialPalette palette;
  final String title;
  final String subtitle;
  final int count;
  final VoidCallback onPlayAll;

  @override
  Widget build(BuildContext context) {
    final colors = YxColors.of(context);
    final wide = MediaQuery.sizeOf(context).width >= 600;
    final artSize = wide ? 124.0 : 96.0;
    return Container(
      decoration: BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: [
            palette.start.withValues(alpha: 0.24),
            Colors.transparent,
          ],
        ),
      ),
      padding: EdgeInsets.fromLTRB(
        wide ? 24 : 18,
        wide ? 20 : 12,
        wide ? 24 : 18,
        wide ? 20 : 16,
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.end,
        children: [
          EditorialArtwork(
            palette: palette,
            size: artSize,
            label: title,
            radius: 12,
          ),
          SizedBox(width: wide ? 22 : 16),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  title,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: wide ? 26 : 22,
                    fontWeight: FontWeight.w700,
                    letterSpacing: -0.4,
                    color: colors.textPrimary,
                  ),
                ),
                const SizedBox(height: 6),
                Text(
                  subtitle,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 13,
                    height: 1.35,
                    color: colors.textSecondary,
                  ),
                ),
                const SizedBox(height: 14),
                Row(
                  children: [
                    FilledButton.icon(
                      style: FilledButton.styleFrom(
                        minimumSize: const Size(0, 38),
                        padding: const EdgeInsets.symmetric(horizontal: 18),
                        shape: const StadiumBorder(),
                      ),
                      onPressed: onPlayAll,
                      icon: const Icon(Icons.play_arrow_rounded, size: 20),
                      label: Text(context.tr('播放全部')),
                    ),
                    const SizedBox(width: 12),
                    Text(
                      context.tr('{count} 首', {'count': count}),
                      style: TextStyle(
                        fontSize: 12.5,
                        color: colors.textTertiary,
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

/// 公开中文榜单详情页：展示榜单曲目并支持一键「播放全部」或点播单曲。
class ChartDetailPage extends ConsumerStatefulWidget {
  const ChartDetailPage({super.key, required this.chart, this.onBack});

  final DiscoverChart chart;

  /// 内嵌在「发现」页内容区时的返回回调（不覆盖侧边栏和底栏）。
  final VoidCallback? onBack;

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
    final palette = discoverChartPalette(widget.chart.id);
    final activeStreamKey = ref.watch(
      playerServiceProvider.select((s) {
        if (!s.hasStreamQueue) return null;
        final i = s.streamIndex;
        if (i < 0 || i >= s.streamQueue.length) return null;
        return s.streamQueue[i].id;
      }),
    );

    return Scaffold(
      appBar: AppBar(
        leading:
            widget.onBack != null ? BackButton(onPressed: widget.onBack) : null,
        backgroundColor: palette.start.withValues(alpha: 0.24),
        surfaceTintColor: Colors.transparent,
        elevation: 0,
      ),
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
              _EditorialHeroHeader(
                palette: palette,
                title: discoverChartTitle(context, widget.chart.id),
                subtitle: discoverChartSubtitle(context, widget.chart.id),
                count: tracks.length,
                onPlayAll: () => _play(tracks, 0),
              ),
              Divider(height: 1, color: colors.divider.withValues(alpha: 0.6)),
              Expanded(
                child: ListView.separated(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                  itemCount: tracks.length,
                  separatorBuilder: (_, __) => Divider(
                    height: 1,
                    indent: 78,
                    color: colors.divider.withValues(alpha: 0.45),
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
  const DailyRecommendPage({super.key, this.onBack});

  /// 内嵌在「发现」页内容区时的返回回调（不覆盖侧边栏和底栏）。
  final VoidCallback? onBack;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final colors = YxColors.of(context);
    final palette = discoverDailyPalette(DateTime.now().day);
    final favIds =
        ref.watch(favoriteIdsProvider).valueOrNull ?? const <String>{};

    return Scaffold(
      appBar: AppBar(
        leading: onBack != null ? BackButton(onPressed: onBack) : null,
        backgroundColor: palette.start.withValues(alpha: 0.24),
        surfaceTintColor: Colors.transparent,
        elevation: 0,
      ),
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
              _EditorialHeroHeader(
                palette: palette,
                title: context.tr('每日推荐'),
                subtitle: context.tr('根据你的红心收藏与听歌记录生成，每天自动换新'),
                count: picks.length,
                onPlayAll: () => ref
                    .read(playerServiceProvider)
                    .playQueue(ids, startIndex: 0),
              ),
              Divider(height: 1, color: colors.divider.withValues(alpha: 0.6)),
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
