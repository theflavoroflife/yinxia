// §7.2 的「播放列表」页：歌单列表（新建 / 改名 / 删除），点进详情。
// 拖拽排序（§7.2 的「自建列表、拖拽排序、批量移除」）在详情页做。
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../../core/models/playlist.dart';
import '../../../features/playlist/providers.dart';
import '../common/views.dart';
import '../theme/theme.dart';
import 'playlist_detail_page.dart';

class PlaylistsPage extends ConsumerWidget {
  const PlaylistsPage(
      {super.key, this.selectedPlaylistId, this.onSelectPlaylist});

  final String? selectedPlaylistId;
  final ValueChanged<String?>? onSelectPlaylist;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final playlists = ref.watch(playlistsProvider);
    return AsyncSectionView(
      async: playlists,
      onRetry: () => ref.invalidate(playlistsProvider),
      data: (context) {
        final items = playlists.requireValue;
        final select = onSelectPlaylist;
        final selected = items
            .where((playlist) => playlist.id == selectedPlaylistId)
            .firstOrNull;
        return Column(
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 12, 16, 8),
              child: Align(
                alignment: Alignment.centerLeft,
                child: FilledButton.tonalIcon(
                  onPressed: () => createPlaylistFromUi(context, ref),
                  icon: const Icon(Icons.add),
                  label: const Text('新建歌单'),
                ),
              ),
            ),
            Expanded(
              child: switch (selected) {
                final playlist? when select != null => PlaylistDetailPage(
                    key: ValueKey(playlist.id),
                    playlist: playlist,
                    onBack: () => select(null),
                  ),
                _ when items.isEmpty => const _NoPlaylistsView(),
                _ => ListView.builder(
                    itemExtent: 56,
                    padding: const EdgeInsets.only(bottom: 24),
                    itemCount: items.length,
                    itemBuilder: (context, i) => _PlaylistTile(
                      playlist: items[i],
                      onOpen: select == null ? null : () => select(items[i].id),
                    ),
                  ),
              },
            ),
          ],
        );
      },
    );
  }
}

/// 新建歌单：问名字 → 建 → 刷新列表。这一页的按钮和桌面侧栏「歌单」
/// 标题行的「+」共用。
Future<void> createPlaylistFromUi(BuildContext context, WidgetRef ref) async {
  final name = await promptPlaylistName(context, title: '新建歌单', initial: '');
  if (name == null || name.trim().isEmpty) return; // 取消或空名。
  final repo = ref.read(playlistRepositoryProvider);
  try {
    await repo.create(name.trim());
    ref.invalidate(playlistsProvider);
  } on Object catch (e) {
    if (context.mounted) {
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text('建不了：$e')));
    }
  }
}

class _PlaylistTile extends ConsumerWidget {
  const _PlaylistTile({required this.playlist, this.onOpen});

  final Playlist playlist;
  final VoidCallback? onOpen;

  Future<void> _rename(BuildContext context, WidgetRef ref) async {
    final name = await promptPlaylistName(context,
        title: '重命名歌单', initial: playlist.name);
    if (name == null || name.trim().isEmpty) return;
    try {
      await ref
          .read(playlistRepositoryProvider)
          .rename(playlist.id, name.trim());
      ref.invalidate(playlistsProvider);
    } on Object catch (e) {
      if (context.mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text('改不了：$e')));
      }
    }
  }

  Future<void> _delete(BuildContext context, WidgetRef ref) async {
    final repo = ref.read(playlistRepositoryProvider);
    // 删歌单删的是组织结构，不碰曲目本身（核心级联清条目），一句话确认够了。
    final ok = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('删除歌单'),
        content: Text('「${playlist.name}」会被删除，里面的曲目不受影响。'),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(context, false),
              child: const Text('取消')),
          FilledButton(
              onPressed: () => Navigator.pop(context, true),
              child: const Text('删除')),
        ],
      ),
    );
    if (ok != true) return;
    try {
      await repo.delete(playlist.id);
      ref.invalidate(playlistsProvider);
    } on Object catch (e) {
      if (context.mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text('删不了：$e')));
      }
    }
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    return ListTile(
      leading: const Icon(Icons.queue_music),
      title: Text(playlist.name, maxLines: 1, overflow: TextOverflow.ellipsis),
      onTap: onOpen ??
          () => Navigator.of(context).push(MaterialPageRoute(
                builder: (_) => PlaylistDetailPage(playlist: playlist),
              )),
      trailing: PopupMenuButton<String>(
        itemBuilder: (context) => const [
          PopupMenuItem(value: 'rename', child: Text('重命名')),
          PopupMenuItem(value: 'delete', child: Text('删除')),
        ],
        onSelected: (action) {
          if (action == 'rename') {
            _rename(context, ref);
          } else if (action == 'delete') {
            _delete(context, ref);
          }
        },
      ),
    );
  }
}

class _NoPlaylistsView extends StatelessWidget {
  const _NoPlaylistsView();

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(Icons.queue_music, size: 56, color: theme.colorScheme.primary),
          const SizedBox(height: 16),
          Text('还没有歌单', style: theme.textTheme.titleMedium),
          const SizedBox(height: 8),
          Text(
            '把常听的歌组织起来，一个歌单就是一种心情。',
            style: theme.textTheme.bodyMedium
                ?.copyWith(color: YxColors.of(context).textSecondary),
          ),
        ],
      ),
    );
  }
}

/// 新建/重命名共用的名字输入框。返回 null 表示取消。
Future<String?> promptPlaylistName(
  BuildContext context, {
  required String title,
  required String initial,
}) {
  final controller = TextEditingController(text: initial);
  return showDialog<String>(
    context: context,
    builder: (context) => AlertDialog(
      title: Text(title),
      content: TextField(
        controller: controller,
        autofocus: true,
        decoration: const InputDecoration(hintText: '歌单名称'),
        onSubmitted: (value) => Navigator.pop(context, value),
      ),
      actions: [
        TextButton(
            onPressed: () => Navigator.pop(context), child: const Text('取消')),
        FilledButton(
            onPressed: () => Navigator.pop(context, controller.text),
            child: const Text('确定')),
      ],
    ),
  );
}
