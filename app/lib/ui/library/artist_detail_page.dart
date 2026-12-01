// §7.2 的艺术家详情页：头图（头像字）+ 曲目列表（按专辑序，专辑名做
// 分组小标题）。从艺术家列表点进来，filter 走 tracks.query 的 artist
// 精确键。
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../../core/models/library.dart';
import '../../../core/models/track.dart';
import '../../../features/library/providers.dart';
import '../../../playback/player_providers.dart';
import '../common/views.dart';
import '../theme/theme.dart';

class ArtistDetailPage extends ConsumerWidget {
  const ArtistDetailPage({super.key, required this.artist});

  final Artist artist;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final tracks = ref.watch(artistTracksProvider(artist.artist));

    return Scaffold(
      appBar:
          AppBar(title: Text(artist.artist.isEmpty ? '未知艺术家' : artist.artist)),
      body: AsyncSectionView(
        async: tracks,
        onRetry: () => ref.invalidate(artistTracksProvider(artist.artist)),
        data: (context) {
          final page = tracks.requireValue;
          return CustomScrollView(
            slivers: [
              SliverPadding(
                padding: const EdgeInsets.fromLTRB(24, 16, 24, 8),
                sliver: SliverToBoxAdapter(child: _Header(artist: artist)),
              ),
              _TrackSliver(tracks: page.items),
            ],
          );
        },
      ),
    );
  }
}

class _Header extends StatelessWidget {
  const _Header({required this.artist});

  final Artist artist;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final name = artist.artist.isEmpty ? '未知艺术家' : artist.artist;
    return Row(
      children: [
        CircleAvatar(
          radius: 44,
          backgroundColor: theme.colorScheme.surfaceContainerHighest,
          child: Text(name.characters.first.toUpperCase(),
              style: theme.textTheme.headlineSmall),
        ),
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
                '${artist.albumCount} 张专辑 · ${artist.trackCount} 首 · '
                '共 ${formatDuration(artist.durationMs)}',
                style: theme.textTheme.bodySmall
                    ?.copyWith(color: YxColors.of(context).textSecondary),
              ),
            ],
          ),
        ),
      ],
    );
  }
}

/// 曲目列表：provider 那边已按 album 升序排好，这里顺着把专辑名当分组
/// 标题插进去。专辑为空（没标签的那堆）不插标题，避免一个「未知专辑」
/// 楔子横在中间。
class _TrackSliver extends ConsumerWidget {
  const _TrackSliver({required this.tracks});

  final List<Track> tracks;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final theme = Theme.of(context);
    return SliverPadding(
      padding: const EdgeInsets.fromLTRB(16, 8, 16, 24),
      sliver: SliverList.builder(
        itemCount: tracks.length,
        itemBuilder: (context, i) {
          final t = tracks[i];
          final previous = i > 0 ? tracks[i - 1] : null;
          final header = previous == null || previous.album != t.album
              ? (t.album.isEmpty
                  ? null
                  : Padding(
                      padding: const EdgeInsets.fromLTRB(8, 16, 8, 4),
                      child: Text(
                        t.album,
                        style: theme.textTheme.labelLarge?.copyWith(
                            color: YxColors.of(context).textSecondary),
                      ),
                    ))
              : null;

          // 点行播放：艺术家详情这个视图顺序入队，从该行开始（§6.3）。
          final row = InkWell(
            onTap: () => playTrackList(ref, tracks, i),
            child: SizedBox(
              height: 40,
              child: Row(
                children: [
                  SizedBox(
                    width: 40,
                    child: Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 8),
                      child: Text('${i + 1}',
                          style: theme.textTheme.bodySmall?.copyWith(
                              color: YxColors.of(context).textSecondary)),
                    ),
                  ),
                  Expanded(
                    child: Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 8),
                      child: Text(t.title,
                          maxLines: 1, overflow: TextOverflow.ellipsis),
                    ),
                  ),
                  SizedBox(
                    width: 64,
                    child: Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 8),
                      child: Text(
                        formatDuration(t.durationMs),
                        style: theme.textTheme.bodySmall?.copyWith(
                            color: YxColors.of(context).textSecondary),
                      ),
                    ),
                  ),
                ],
              ),
            ),
          );

          // itemBuilder 只能返回一个 widget：有分组头就把头和行合成 Column，
          // SliverList 的 itemExtent 不能用（行高不等），交给自撑。
          return header == null
              ? row
              : Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  header,
                  row,
                ]);
        },
      ),
    );
  }
}
