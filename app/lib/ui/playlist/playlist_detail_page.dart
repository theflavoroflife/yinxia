// §7.2 的歌单详情：条目列表 + 拖拽排序（ReorderableListView →
// playlist.moveItem 的 before/after 语义，§5.3 分数索引）+ 移除条目。
// 加曲目从歌曲列表的 ⋯ 菜单进（「加入歌单」）。
//
// 拖拽落定后不做本地乐观重排：moveItem 是进程内调用（DLL 本地、毫秒级），
// invalidate 重查拿到的是核心算好的权威 sortKey 顺序，避免本地序和
// 解析中的曲目详情两份数据打架。
//
// 2026-12-02 起和网易云的歌单页一个样子（design.md §7.3 落地注）：头部
// （封面 + 歌单名 + 「▶ 播放全部」）+ 共用的曲目表（track_table.dart），
// 行尾是拖拽手柄和「从歌单移除」。窄屏（2026-12-10）的页头是横排的小封面
// + 名字 + 操作排，AppBar 只留返回和歌单操作。
import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../../config/app_config.dart';
import '../../../config/providers.dart';
import '../../../core/models/playlist.dart';
import '../../../core/models/track.dart';
import '../../../features/playlist/providers.dart';
import '../../../features/library/providers.dart' show libraryRootsProvider;
import '../../../features/sources/providers.dart'
    show cachedTrackIdsProvider, offlineCacheProvider;
import '../../../features/sync/l2_sync.dart';
import '../../../features/sync/providers.dart';
import '../../../playback/player_providers.dart';
import '../common/playlist_cover.dart';
import '../common/track_selection.dart';
import '../common/track_table.dart';
import '../common/views.dart';
import '../theme/theme.dart';
import 'playlists_page.dart' show setPlaylistLocalOnlyFromUi;

class PlaylistDetailPage extends ConsumerWidget {
  const PlaylistDetailPage({
    super.key,
    required this.playlist,
    this.onBack,
    this.onReplaced,
  });

  final Playlist playlist;
  final VoidCallback? onBack;

  /// 歌单从仅本机改回同步时核心会换 id（§19.11）；壳拿着旧 id 找不到歌单，
  /// 要用它换过去。手机上推出来的路由自己换一页，不用它。
  final ValueChanged<String>? onReplaced;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final trackRows = ref.watch(playlistTrackRowsProvider(playlist.id));
    final l2 = ref.watch(l2SyncProvider);
    final roots = ref.watch(libraryRootsProvider).valueOrNull ?? const [];
    final hasRemote = trackRows.valueOrNull?.any((row) =>
            row.track != null &&
            roots.any(
                (root) => root.id == row.track!.rootId && root.isRemote)) ??
        false;
    final syncOn = ref.watch(appConfigProvider).syncMode != SyncMode.off;
    final back = onBack;
    final toolbar = AppBar(
      primary: back == null,
      leading: back == null ? null : BackButton(onPressed: back),
      // 有曲目时页头自己写着歌单名（宽屏内嵌、窄屏推成路由都一样，窄屏
      // 2026-12-10 起页头是横排的，名字就在封面旁边），AppBar 不重复写。
      title: trackRows.valueOrNull?.isNotEmpty == true
          ? null
          : Text(playlist.name),
      actions: [
        if (hasRemote || l2 != null)
          _CarryButton(
              playlistId: playlist.id,
              l2: l2,
              rows: trackRows.valueOrNull ?? const []),
        // 「仅本机」开关（§19.14）：同步关着时不显示。
        if (syncOn)
          PopupMenuButton<String>(
            tooltip: '歌单操作',
            icon: const Icon(Icons.more_vert),
            onSelected: (_) => _toggleLocalOnly(context, ref),
            itemBuilder: (_) => [
              PopupMenuItem(
                  value: 'localOnly',
                  child: Text(playlist.localOnly ? '开始同步' : '设为仅本机')),
            ],
          ),
      ],
    );
    final body = AsyncSectionView(
      async: trackRows,
      onRetry: () {
        ref.invalidate(playlistItemsProvider(playlist.id));
        ref.invalidate(playlistTrackRowsProvider(playlist.id));
      },
      data: (context) {
        final rows = trackRows.requireValue;
        if (rows.isEmpty) return const _EmptyPlaylistView();
        final playable = <Track>[];
        final playableIndices = <String, int>{};
        var totalMs = 0;
        for (final row in rows) {
          final track = row.track;
          if (track == null) continue;
          playableIndices[row.item.id] = playable.length;
          playable.add(track);
          totalMs += track.durationMs;
        }
        // 头部没有封面时画在渐变块上的图标：仅本机的歌单换一把小锁（§19.14）。
        final headerIcon = playlist.localOnly
            ? Icons.phonelink_lock_outlined
            : Icons.queue_music;
        return Column(
          children: [
            TrackListHeader(
              title: playlist.name,
              // 头几首的封面拼成歌单封面（§7.2 落地注「歌单封面」）；一张都
              // 没有就退回渐变块 + 图标。仅本机的小锁画在封面角上。
              cover: PlaylistCover(
                trackIds: rows.map((row) => row.item.trackId).nonNulls.toList(),
                icon: headerIcon,
                locked: playlist.localOnly,
              ),
              icon: headerIcon,
              meta: '${playlist.localOnly ? '仅本机 · ' : ''}'
                  '${rows.length} 首 · 共 ${formatDuration(totalMs)}',
              actions: [
                PlayAllButton(
                  onPressed: playable.isEmpty
                      ? null
                      : () => unawaited(playTrackList(ref, playable, 0)),
                ),
              ],
            ),
            const TrackTableHeader(actionsWidth: trackActionWidth * 2),
            Expanded(
              // 多选和键盘（common/track_selection.dart）：表里是库内的曲目，
              // 在线条目的占位行不算。
              child: SelectableTrackList(
                tracks: playable,
                onPlay: (i) => unawaited(playTrackList(ref, playable, i)),
                child: _PlaylistReorderList(
                  rows: rows,
                  playlistId: playlist.id,
                  onPlay: (itemId) => unawaited(
                    playTrackList(ref, playable, playableIndices[itemId]!),
                  ),
                  onReorder: (oldIndex, newIndex) =>
                      _onReorder(context, ref, rows, oldIndex, newIndex),
                ),
              ),
            ),
          ],
        );
      },
    );
    if (back == null) return Scaffold(appBar: toolbar, body: body);
    return Column(children: [toolbar, Expanded(child: body)]);
  }

  /// 菜单里的「设为仅本机 / 开始同步」（逻辑在 playlists_page.dart）。改回同步
  /// 换了 id：壳里的那一页交给 [onReplaced]；推出来的路由换一页新的。
  Future<void> _toggleLocalOnly(BuildContext context, WidgetRef ref) async {
    final newId = await setPlaylistLocalOnlyFromUi(
        context, ref, playlist, !playlist.localOnly);
    if (newId == null || newId == playlist.id) return;
    final replaced = onReplaced;
    if (replaced != null) {
      replaced(newId);
      return;
    }
    if (!context.mounted) return;
    final updated = (await ref.read(playlistsProvider.future))
        .where((p) => p.id == newId)
        .firstOrNull;
    if (updated == null || !context.mounted) return;
    await Navigator.of(context).pushReplacement(MaterialPageRoute(
        builder: (_) => PlaylistDetailPage(playlist: updated)));
  }

  Future<void> _onReorder(
    BuildContext context,
    WidgetRef ref,
    List<PlaylistTrackRow> rows,
    int oldIndex,
    int newIndex,
  ) async {
    if (oldIndex < 0 || oldIndex >= rows.length) return;
    // onReorderItem 的 newIndex 已按「先移除 oldIndex 再插入」调好（框架
    // 内部做了 -1），且原地放下不会回调，这里不用再自己调。
    final insertAt = newIndex;
    if (insertAt < 0 || insertAt >= rows.length || insertAt == oldIndex) return;

    // 邻居语义（对拖之前的 items 说）：
    // - 拖到末尾 → after 最后一条；拖到开头 → before 第一条；
    // - 向下拖 → 落在 items[insertAt] 之后；向上拖 → 之前。
    String? before, after;
    final neighborId = rows[insertAt].item.id;
    if (oldIndex < insertAt) {
      after = neighborId;
    } else {
      before = neighborId;
    }
    final moved = rows[oldIndex].item;

    try {
      await ref.read(playlistRepositoryProvider).moveItem(
            playlist.id,
            moved.id,
            beforeItemId: before,
            afterItemId: after,
          );
    } on Object catch (e) {
      if (context.mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text('挪不动：$e')));
      }
      return; // 失败保持原序，不 invalidate（核心没改）。
    }
    if (context.mounted) ref.invalidate(playlistItemsProvider(playlist.id));
  }
}

/// 条目行：序号/标题/时长 + 拖拽手柄 + 移除。trackRef 的在线条目显示
/// 占位标题（试听/下载是 M5 的 UI）。
class _PlaylistReorderList extends ConsumerWidget {
  const _PlaylistReorderList({
    required this.rows,
    required this.playlistId,
    required this.onPlay,
    required this.onReorder,
  });

  final List<PlaylistTrackRow> rows;
  final String playlistId;
  final void Function(String) onPlay;
  final void Function(int, int) onReorder;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    return ReorderableListView.builder(
      itemCount: rows.length,
      onReorderItem: onReorder,
      itemExtent: trackRowExtent,
      padding: const EdgeInsets.only(bottom: 24),
      proxyDecorator: _dragProxy,
      // 框架的默认手柄关掉自己来：桌面端它会在每行行尾叠一个 24px 的拖拽
      // 图标，正好盖在 ✕ 的右半上（点那里变成拖拽而不是移除）；手机端是
      // 整行长按，这个下面自己包。
      buildDefaultDragHandles: false,
      itemBuilder: (context, i) {
        final (:item, :track) = rows[i];
        if (track == null) {
          return _OnlineRow(key: ValueKey(item.id), index: i);
        }
        return ReorderableDelayedDragStartListener(
          key: ValueKey(item.id),
          index: i,
          // 长按整行拖拽（手机上的主要方式）；轻点仍是播放。
          child: TrackRow(
            track: track,
            index: i,
            actions: [
              // 显式手柄。监听器撑满行尾那一格（40×50）：18px 的图标本身
              // 在手机上太难点中。
              SizedBox.expand(
                child: ReorderableDragStartListener(
                  index: i,
                  child: Center(
                    child: Icon(Icons.drag_handle,
                        size: 18, color: YxColors.of(context).textTertiary),
                  ),
                ),
              ),
              IconButton(
                icon: const Icon(Icons.close, size: 20),
                tooltip: '从歌单移除',
                onPressed: () => _removeItems(context, ref, [track]),
              ),
            ],
            // 库内曲目按视图顺序入队，从该行开始（§6.3）。
            onTap: () => onPlay(item.id),
            // 右键菜单（桌面）多一项，和行尾的 ✕ 做同一件事；多选时对
            // 选中的那几行一起做。
            extraMenuItems: const [
              PopupMenuItem(value: 'remove', child: Text('从歌单移除')),
            ],
            onExtraMenuSelected: (_, tracks) =>
                _removeItems(context, ref, tracks),
          ),
        );
      },
    );
  }

  /// 「从歌单移除」：行尾的 ✕ 交回来一行；右键菜单在多选时交回来选中的那
  /// 几行。选中按曲目 id 记，同一首在歌单里出现两次时两条都算。
  Future<void> _removeItems(
      BuildContext context, WidgetRef ref, List<Track> tracks) async {
    final trackIds = {for (final track in tracks) track.id};
    final itemIds = [
      for (final (:item, :track) in rows)
        if (track != null && trackIds.contains(track.id)) item.id,
    ];
    final scaffold = ScaffoldMessenger.of(context);
    try {
      // itemIds 是条目 id 不是曲目 id（PlaylistRepository 的注释）；
      // 已被移除的条目返回 0 而不是报错，天然容忍竞态。
      await ref
          .read(playlistRepositoryProvider)
          .removeItems(playlistId, itemIds);
    } on Object catch (e) {
      if (context.mounted) {
        scaffold.showSnackBar(SnackBar(content: Text('移除失败：$e')));
      }
      return;
    }
    if (context.mounted) ref.invalidate(playlistItemsProvider(playlistId));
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

/// trackRef 的在线条目（没下载，库里没有）：占位一行，没得播。
class _OnlineRow extends StatelessWidget {
  const _OnlineRow({super.key, required this.index});

  final int index;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return ListTile(
      dense: true,
      leading: SizedBox(
        width: 32,
        child: Center(
          child: Text('${index + 1}',
              style: theme.textTheme.bodySmall
                  ?.copyWith(color: YxColors.of(context).textSecondary)),
        ),
      ),
      title: const Text('在线曲目（下载后可播放）'),
      subtitle: Text('来自在线曲源',
          style: theme.textTheme.bodySmall
              ?.copyWith(color: YxColors.of(context).textSecondary)),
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
  const _CarryButton({required this.playlistId, required this.rows, this.l2});

  final String playlistId;
  final List<PlaylistTrackRow> rows;
  final L2Sync? l2;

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
    final container = ProviderScope.containerOf(context, listen: false);
    final config = ref.read(appConfigProvider);
    final l2 = widget.l2;
    final roots = ref.read(libraryRootsProvider).valueOrNull ?? const [];
    final remoteIds = widget.rows
        .map((row) => row.track)
        .whereType<Track>()
        .where((track) =>
            roots.any((root) => root.id == track.rootId && root.isRemote))
        .map((track) => track.id)
        .toList();
    final on = config.toggleCarryPlaylist(widget.playlistId);
    await config.save();
    if (mounted) setState(() => _carried = on);
    // 桌面上可以在下载期间换歌单，缓存任务继续由应用的容器管理。
    var skipped = 0;
    if (remoteIds.isNotEmpty && on) {
      final cache = await container.read(offlineCacheProvider.future);
      final results = await Future.wait(remoteIds.map((id) async {
        try {
          return await cache.download(id, pinned: true);
        } on Object {
          return false;
        }
      }));
      skipped = results.where((stored) => !stored).length;
    } else if (remoteIds.isNotEmpty) {
      final cache = await container.read(offlineCacheProvider.future);
      await cache.pin(remoteIds, false);
    }
    if (remoteIds.isNotEmpty) container.invalidate(cachedTrackIdsProvider);
    if (l2 != null) {
      final report = await l2.plan();
      if (messenger.mounted) {
        messenger.showSnackBar(SnackBar(content: Text(report.summary())));
      }
    } else if (messenger.mounted) {
      messenger.showSnackBar(
          SnackBar(content: Text(on ? '已开始缓存歌单中的远程歌曲' : '已取消钉住，缓存将按空间规则清理')));
      if (skipped > 0) {
        messenger.showSnackBar(
            SnackBar(content: Text('$skipped 首未能缓存，检查网络和“仅 Wi-Fi 下载”设置')));
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    return IconButton(
      icon: Icon(_carried
          ? Icons.download_for_offline
          : Icons.download_for_offline_outlined),
      tooltip: _carried
          ? '取消随身携带'
          : widget.l2 != null
              ? '随身携带（从同步服务器拉到本机）'
              : '随身携带（缓存歌单中的远程歌曲）',
      onPressed: _toggle,
    );
  }
}
