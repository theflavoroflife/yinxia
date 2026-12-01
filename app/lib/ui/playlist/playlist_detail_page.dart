// §7.2 的歌单详情：条目列表 + 拖拽排序（ReorderableListView →
// playlist.moveItem 的 before/after 语义，§5.3 分数索引）+ 移除条目。
// 加曲目从歌曲列表的 ⋯ 菜单进（「加入歌单」）。
//
// 拖拽落定后不做本地乐观重排：moveItem 是进程内调用（DLL 本地、毫秒级），
// invalidate 重查拿到的是核心算好的权威 sortKey 顺序，避免本地序和
// 解析中的曲目详情两份数据打架。
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../../config/providers.dart';
import '../../../core/models/playlist.dart';
import '../../../core/models/track.dart';
import '../../../features/library/data/library_repository.dart';
import '../../../features/library/providers.dart';
import '../../../features/playlist/providers.dart';
import '../../../features/sync/l2_sync.dart';
import '../../../features/sync/providers.dart';
import '../../../playback/player_providers.dart';
import '../common/views.dart';
import '../theme/theme.dart';

/// 歌单条目对应的曲目详情（trackRef 的在线条目为 null）。
/// watch 歌单条目 provider，条目一变（拖拽/移除后 invalidate）曲目跟着重解析。
final playlistTracksProvider =
    FutureProvider.autoDispose.family<List<Track?>, String>((ref, id) async {
  final items = await ref.watch(playlistItemsProvider(id).future);
  final library = ref.watch(libraryRepositoryProvider);
  return [
    for (final item in items)
      if (item.trackId == null || item.trackId!.isEmpty)
        null // trackRef 的在线条目（M5 的播放目标）。
      else
        await _getTrackOrNull(library, item.trackId!),
  ];
});

/// 曲目可能已被移出库（favorite/playlist 不级联）：解析失败按缺席处理。
Future<Track?> _getTrackOrNull(LibraryRepository library, String id) async {
  try {
    return await library.getTrack(id);
  } on Object {
    return null;
  }
}

class PlaylistDetailPage extends ConsumerWidget {
  const PlaylistDetailPage({super.key, required this.playlist});

  final Playlist playlist;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final items = ref.watch(playlistItemsProvider(playlist.id));
    // 「随身携带」（L2 文件同步，requirements §8.4）：只有配对了同步服务器才有
    // 意义——歌就是从那儿拉的。
    final l2 = ref.watch(l2SyncProvider);
    return Scaffold(
      appBar: AppBar(
        title: Text(playlist.name),
        actions: [
          if (l2 != null) _CarryButton(playlistId: playlist.id, l2: l2),
        ],
      ),
      body: AsyncSectionView(
        async: items,
        onRetry: () => ref.invalidate(playlistItemsProvider(playlist.id)),
        data: (context) {
          if (items.requireValue.isEmpty) return const _EmptyPlaylistView();
          return Consumer(
            builder: (context, ref, _) {
              final tracks = ref.watch(playlistTracksProvider(playlist.id));
              return AsyncSectionView(
                async: tracks,
                onRetry: () =>
                    ref.invalidate(playlistTracksProvider(playlist.id)),
                data: (context) => _PlaylistReorderList(
                  items: items.requireValue,
                  tracks: tracks.requireValue,
                  playlistId: playlist.id,
                  onReorder: (oldIndex, newIndex) =>
                      _onReorder(ref, oldIndex, newIndex),
                ),
              );
            },
          );
        },
      ),
    );
  }

  Future<void> _onReorder(WidgetRef ref, int oldIndex, int newIndex) async {
    final items = ref.read(playlistItemsProvider(playlist.id)).requireValue;
    if (oldIndex < 0 || oldIndex >= items.length) return;
    // onReorderItem 的 newIndex 已按「先移除 oldIndex 再插入」调好（框架
    // 内部做了 -1），且原地放下不会回调，这里不用再自己调。
    final insertAt = newIndex;
    if (insertAt < 0 || insertAt >= items.length) return;

    // 邻居语义（对拖之前的 items 说）：
    // - 拖到末尾 → after 最后一条；拖到开头 → before 第一条；
    // - 向下拖 → 落在 items[insertAt] 之后；向上拖 → 之前。
    String? before, after;
    if (insertAt == items.length - 1) {
      after = items.last.id;
    } else if (insertAt == 0) {
      before = items.first.id;
    } else if (oldIndex < insertAt) {
      after = items[insertAt].id;
    } else {
      before = items[insertAt].id;
    }
    final moved = items[oldIndex];

    try {
      await ref.read(playlistRepositoryProvider).moveItem(
            playlist.id,
            moved.id,
            beforeItemId: before,
            afterItemId: after,
          );
    } on Object catch (e) {
      if (ref.context.mounted) {
        ScaffoldMessenger.of(ref.context)
            .showSnackBar(SnackBar(content: Text('挪不动：$e')));
      }
      return; // 失败保持原序，不 invalidate（核心没改）。
    }
    ref.invalidate(playlistItemsProvider(playlist.id));
  }
}

/// 条目行：序号/标题/时长 + 拖拽手柄 + 移除。trackRef 的在线条目显示
/// 占位标题（试听/下载是 M5 的 UI）。
class _PlaylistReorderList extends ConsumerWidget {
  const _PlaylistReorderList({
    required this.items,
    required this.tracks,
    required this.playlistId,
    required this.onReorder,
  });

  final List<PlaylistItem> items;
  final List<Track?> tracks;
  final String playlistId;
  final void Function(int, int) onReorder;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    return ReorderableListView.builder(
      itemCount: items.length,
      onReorderItem: onReorder,
      padding: const EdgeInsets.only(bottom: 24),
      proxyDecorator: _dragProxy,
      itemBuilder: (context, i) {
        final item = items[i];
        final track = i < tracks.length ? tracks[i] : null;
        // 能播的曲目平铺 + 点到的行在其中的位置（在线占位条目没有
        // 对应曲目，让那一行不可点）。
        final playable = <Track>[];
        var playableIndex = -1;
        for (var j = 0; j < tracks.length; j++) {
          final t = tracks[j];
          if (t == null) continue;
          if (j == i) playableIndex = playable.length;
          playable.add(t);
        }
        return _PlaylistRow(
          key: ValueKey(item.id),
          index: i,
          item: item,
          track: track,
          tracks: playable,
          playableIndex: playableIndex,
          onRemove: () => _removeItem(context, ref, item),
        );
      },
    );
  }

  Future<void> _removeItem(
      BuildContext context, WidgetRef ref, PlaylistItem item) async {
    final scaffold = ScaffoldMessenger.of(context);
    try {
      // itemIds 是条目 id 不是曲目 id（PlaylistRepository 的注释）；
      // 已被移除的条目返回 0 而不是报错，天然容忍竞态。
      await ref
          .read(playlistRepositoryProvider)
          .removeItems(playlistId, [item.id]);
    } on Object catch (e) {
      scaffold.showSnackBar(SnackBar(content: Text('移除失败：$e')));
      return;
    }
    ref.invalidate(playlistItemsProvider(playlistId));
  }

  // 拖起来的幽灵行：浮起 + 阴影，和静置行区分开。
  Widget _dragProxy(Widget child, int index, Animation<double> animation) {
    return AnimatedBuilder(
      animation: animation,
      builder: (context, child) {
        final theme = Theme.of(context);
        return Material(
          color: theme.colorScheme.surfaceContainerHighest,
          elevation: 4,
          borderRadius: BorderRadius.circular(8),
          child: child,
        );
      },
      child: child,
    );
  }
}

class _PlaylistRow extends ConsumerWidget {
  const _PlaylistRow({
    super.key,
    required this.index,
    required this.item,
    required this.track,
    required this.tracks,
    required this.playableIndex,
    required this.onRemove,
  });

  final int index;
  final PlaylistItem item;
  final Track? track;

  /// 视图里能播的曲目（在线占位条目不在内）。
  final List<Track> tracks;

  /// 点到的行在 [tracks] 里的位置；-1 = 这一行是在线占位，没得播。
  final int playableIndex;
  final VoidCallback onRemove;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final theme = Theme.of(context);
    final title = track?.title ?? '在线曲目（下载后可播放）';
    final subtitle = track == null
        ? '来自在线曲源'
        : '${track!.displayArtist} · ${formatDuration(track!.durationMs)}';
    return ListTile(
      key: key,
      dense: true,
      leading: SizedBox(
        width: 32,
        child: Center(
          child: Text('${index + 1}',
              style: theme.textTheme.bodySmall
                  ?.copyWith(color: YxColors.of(context).textSecondary)),
        ),
      ),
      title: Text(title, maxLines: 1, overflow: TextOverflow.ellipsis),
      subtitle: Text(
        subtitle,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: theme.textTheme.bodySmall
            ?.copyWith(color: YxColors.of(context).textSecondary),
      ),
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          // ReorderableListView 自带长按整行拖拽，这是显式手柄。
          ReorderableDragStartListener(
            index: index,
            child: const Icon(Icons.drag_handle),
          ),
          IconButton(
            icon: const Icon(Icons.close, size: 20),
            tooltip: '从歌单移除',
            onPressed: onRemove,
          ),
        ],
      ),
      // 在线占位条目没得播（本地队列只有库内曲目）；其余按视图顺序
      // 入队，从该行开始（§6.3）。
      onTap: playableIndex < 0
          ? null
          : () => playTrackList(ref, tracks, playableIndex),
    );
  }
}

class _EmptyPlaylistView extends StatelessWidget {
  const _EmptyPlaylistView();

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(Icons.queue_music, size: 56, color: theme.colorScheme.primary),
          const SizedBox(height: 16),
          Text('歌单还是空的', style: theme.textTheme.titleMedium),
          const SizedBox(height: 8),
          Text(
            '去歌曲列表点 ⋯ 选「加入歌单」。',
            style: theme.textTheme.bodyMedium
                ?.copyWith(color: YxColors.of(context).textSecondary),
          ),
        ],
      ),
    );
  }
}

/// 「随身携带」开关（L2 文件同步）。自己做状态：AppConfig 是可变对象、
/// appConfigProvider 是值 provider，改了它这个图标不会自己翻。
class _CarryButton extends ConsumerStatefulWidget {
  const _CarryButton({required this.playlistId, required this.l2});

  final String playlistId;
  final L2Sync l2;

  @override
  ConsumerState<_CarryButton> createState() => _CarryButtonState();
}

class _CarryButtonState extends ConsumerState<_CarryButton> {
  late bool _carried = ref
      .read(appConfigProvider)
      .syncCarryPlaylists
      .contains(widget.playlistId);

  Future<void> _toggle() async {
    final messenger = ScaffoldMessenger.of(context);
    final config = ref.read(appConfigProvider);
    final on = config.toggleCarryPlaylist(widget.playlistId);
    await config.save();
    setState(() => _carried = on);
    final report = await widget.l2.plan();
    messenger.showSnackBar(SnackBar(content: Text(report.summary())));
  }

  @override
  Widget build(BuildContext context) {
    return IconButton(
      icon: Icon(_carried
          ? Icons.download_for_offline
          : Icons.download_for_offline_outlined),
      tooltip: _carried ? '取消随身携带' : '随身携带（从同步服务器拉到本机）',
      onPressed: _toggle,
    );
  }
}
