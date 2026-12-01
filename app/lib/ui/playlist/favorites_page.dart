// §7.2 的「我喜欢的」页：收藏列表（红心可再点取消）。收藏/歌单的 FFI
// 不发事件（providers.dart 文件头），取消收藏后显式 invalidate。
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../../core/models/track.dart';
import '../../../features/playlist/providers.dart';
import '../../../playback/player_providers.dart';
import '../common/views.dart';
import '../theme/theme.dart';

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
        return ListView.builder(
          itemExtent: 56,
          padding: const EdgeInsets.symmetric(vertical: 8),
          itemCount: items.length,
          itemBuilder: (context, i) =>
              _FavoriteTile(track: items[i], view: items, index: i),
        );
      },
    );
  }
}

class _FavoriteTile extends ConsumerWidget {
  // view：整个视图的曲目（点行播放要整体入队）。
  const _FavoriteTile(
      {required this.track, required this.view, required this.index});

  final Track track;
  final List<Track> view;
  final int index;

  Future<void> _unfavorite(WidgetRef ref) async {
    await ref.read(playlistRepositoryProvider).setFavorite(track.id, false);
    // 没有 favorite.changed 事件：改完自己失效，红心列（songs 页）跟着换。
    ref.invalidate(favoriteIdsProvider);
    ref.invalidate(favoriteTracksProvider);
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final theme = Theme.of(context);
    return ListTile(
      dense: true,
      title: Text(track.title, maxLines: 1, overflow: TextOverflow.ellipsis),
      subtitle: Text(
        '${track.displayArtist} · ${formatDuration(track.durationMs)}',
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: theme.textTheme.bodySmall
            ?.copyWith(color: YxColors.of(context).textSecondary),
      ),
      // 取消收藏不是危险操作（再点回来就是），不需要确认框。
      trailing: IconButton(
        icon: Icon(Icons.favorite, color: YxColors.of(context).primary),
        tooltip: '取消收藏',
        onPressed: () => _unfavorite(ref),
      ),
      // 点行播放：收藏视图顺序入队，从该行开始（§6.3）。
      onTap: () => playTrackList(ref, view, index),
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
          Text('还没有收藏', style: theme.textTheme.titleMedium),
          const SizedBox(height: 8),
          Text(
            '在歌曲列表点亮红心，喜欢的歌就会收进这里。',
            style: theme.textTheme.bodyMedium
                ?.copyWith(color: YxColors.of(context).textSecondary),
          ),
        ],
      ),
    );
  }
}
