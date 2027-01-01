// §7.2 的「播放列表」页：歌单列表（新建 / 改名 / 删除），点进详情。
// 拖拽排序（§7.2 的「自建列表、拖拽排序、批量移除」）在详情页做。
// 歌单「仅本机」（design.md §19.11 / §19.14）：新建对话框里的复选框、行尾菜单的
// 「设为仅本机 / 开始同步」、仅本机歌单的小锁图标。
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:yinxia/l10n/yx_l10n.dart';

import '../../../config/app_config.dart';
import '../../../config/providers.dart' show appConfigProvider;
import '../../../core/models/playlist.dart';
import '../../../features/playlist/providers.dart';
import '../common/playlist_cover.dart';
import '../common/views.dart';
import '../theme/theme.dart';
import 'playlist_detail_page.dart';

class PlaylistsPage extends ConsumerWidget {
  const PlaylistsPage({super.key, this.onOpenPlaylist});

  final ValueChanged<String>? onOpenPlaylist;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final playlists = ref.watch(playlistsProvider);
    return AsyncSectionView(
      async: playlists,
      onRetry: () => ref.invalidate(playlistsProvider),
      data: (context) {
        final items = playlists.requireValue;
        final open = onOpenPlaylist;
        return Column(
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 12, 16, 8),
              child: Align(
                alignment: Alignment.centerLeft,
                child: FilledButton.tonalIcon(
                  onPressed: () => createPlaylistFromUi(context, ref),
                  icon: const Icon(Icons.add),
                  label: Text(context.tr('新建歌单')),
                ),
              ),
            ),
            Expanded(
              child: items.isEmpty
                  ? const _NoPlaylistsView()
                  : ListView.builder(
                      itemExtent: PlaylistTile.tileExtent,
                      padding: const EdgeInsets.only(bottom: 24),
                      itemCount: items.length,
                      itemBuilder: (context, i) => PlaylistTile(
                        playlist: items[i],
                        onOpen: open == null ? null : () => open(items[i].id),
                      ),
                    ),
            ),
          ],
        );
      },
    );
  }
}

/// 新建歌单：问名字（同步开着时顺带问「仅本机」）→ 建 → 刷新列表。这一页的
/// 按钮和桌面侧栏「歌单」标题行的「+」共用。
Future<void> createPlaylistFromUi(BuildContext context, WidgetRef ref) async {
  final syncOn = ref.read(appConfigProvider).syncMode != SyncMode.off;
  final answer = await promptNewPlaylist(context, offerLocalOnly: syncOn);
  if (answer == null || answer.name.trim().isEmpty) return; // 取消或空名。
  final repo = ref.read(playlistRepositoryProvider);
  try {
    await repo.create(answer.name.trim(), localOnly: answer.localOnly);
    ref.invalidate(playlistsProvider);
  } on Object catch (e) {
    if (context.mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(context.tr('建不了：{error}', {'error': e}))));
    }
  }
}

/// 「设为仅本机」/「开始同步」（design.md §19.11 / §19.14）。设为仅本机前确认
/// 一句；改回同步时核心会换歌单 id，返回新 id（打开着的详情页要换过去）。
/// 没改成 / 用户取消返回 null。
Future<String?> setPlaylistLocalOnlyFromUi(
  BuildContext context,
  WidgetRef ref,
  Playlist playlist,
  bool value,
) async {
  if (value) {
    final ok = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(context.tr('设为仅本机？')),
        content: Text(
            context.tr('其他设备上的「{name}」会保留，但从此不再同步。', {'name': playlist.name})),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(context, false),
              child: Text(context.tr('取消'))),
          FilledButton(
              onPressed: () => Navigator.pop(context, true),
              child: Text(context.tr('设为仅本机'))),
        ],
      ),
    );
    if (ok != true) return null;
  }
  try {
    final newId = await ref
        .read(playlistRepositoryProvider)
        .setLocalOnly(playlist.id, value);
    // 随身携带（L2）按歌单 id 记着，换了 id 要跟着换。
    final config = ref.read(appConfigProvider);
    if (newId != playlist.id &&
        config.syncCarryPlaylists.contains(playlist.id)) {
      config.syncCarryPlaylists = [
        for (final c in config.syncCarryPlaylists)
          if (c == playlist.id) newId else c,
      ];
      await config.save();
    }
    ref.invalidate(playlistsProvider);
    return newId;
  } on Object catch (e) {
    if (context.mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(context.tr('改不了：{error}', {'error': e}))));
    }
    return null;
  }
}

/// 新建歌单对话框的答案。
typedef NewPlaylistAnswer = ({String name, bool localOnly});

/// 歌单列表的一行：封面（头几首的封面拼图，§7.2 落地注「歌单封面」）+ 名字 +
/// 首数，行尾菜单（重命名 / 仅本机 / 删除）。「播放列表」页和手机端的「我的」
/// 页（mine_page.dart）共用。
///
/// 封面和首数要查歌单内容（playlistItemsProvider，详情页查的是同一份）：每行
/// 一次查询，没查到之前画占位封面、不写首数。
class PlaylistTile extends ConsumerWidget {
  const PlaylistTile({super.key, required this.playlist, this.onOpen});

  final Playlist playlist;
  final VoidCallback? onOpen;

  /// 行高和行首封面的大小。
  static const tileExtent = 60.0;
  static const _coverSize = 46.0;

  Future<void> _rename(BuildContext context, WidgetRef ref) async {
    final name = await promptPlaylistName(context,
        title: context.tr('重命名歌单'), initial: playlist.name);
    if (name == null || name.trim().isEmpty) return;
    try {
      await ref
          .read(playlistRepositoryProvider)
          .rename(playlist.id, name.trim());
      ref.invalidate(playlistsProvider);
    } on Object catch (e) {
      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(content: Text(context.tr('改不了：{error}', {'error': e}))));
      }
    }
  }

  Future<void> _delete(BuildContext context, WidgetRef ref) async {
    final repo = ref.read(playlistRepositoryProvider);
    // 删歌单删的是组织结构，不碰曲目本身（核心级联清条目），一句话确认够了。
    final ok = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(context.tr('删除歌单')),
        content: Text(
            context.tr('「{name}」会被删除，里面的曲目不受影响。', {'name': playlist.name})),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(context, false),
              child: Text(context.tr('取消'))),
          FilledButton(
              onPressed: () => Navigator.pop(context, true),
              child: Text(context.tr('删除'))),
        ],
      ),
    );
    if (ok != true) return;
    try {
      await repo.delete(playlist.id);
      ref.invalidate(playlistsProvider);
    } on Object catch (e) {
      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(content: Text(context.tr('删不了：{error}', {'error': e}))));
      }
    }
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    // 同步关着时「仅本机」没有意义，菜单里不列。
    final syncOn = ref.watch(appConfigProvider).syncMode != SyncMode.off;
    // 用 playlistTrackRowsProvider 过滤掉已删除/失效的占位条目，保证列表里的
    // 「N 首」和封面拼图与点进详情页后真实可见的曲目一致。
    final rows = ref.watch(playlistTrackRowsProvider(playlist.id)).valueOrNull;
    final items = rows == null
        ? const <PlaylistItem>[]
        : [
            for (final r in rows)
              if (r.track != null) r.item,
          ];
    return ListTile(
      leading: playlist.localOnly
          ? Tooltip(message: context.tr('仅本机，不同步'), child: _cover(items))
          : _cover(items),
      title: Text(playlist.name, maxLines: 1, overflow: TextOverflow.ellipsis),
      subtitle:
          items.isEmpty ? null : Text(context.tr('{n} 首', {'n': items.length})),
      onTap: onOpen ??
          () => Navigator.of(context).push(MaterialPageRoute(
                builder: (_) => PlaylistDetailPage(playlist: playlist),
              )),
      trailing: PopupMenuButton<String>(
        itemBuilder: (context) => [
          PopupMenuItem(value: 'rename', child: Text(context.tr('重命名'))),
          if (syncOn)
            PopupMenuItem(
                value: 'localOnly',
                child: Text(playlist.localOnly
                    ? context.tr('开始同步')
                    : context.tr('设为仅本机'))),
          PopupMenuItem(value: 'delete', child: Text(context.tr('删除'))),
        ],
        onSelected: (action) {
          if (action == 'rename') {
            _rename(context, ref);
          } else if (action == 'delete') {
            _delete(context, ref);
          } else if (action == 'localOnly') {
            setPlaylistLocalOnlyFromUi(
                context, ref, playlist, !playlist.localOnly);
          }
        },
      ),
    );
  }

  /// 行首的封面：46 的圆角方块，一张封面都没有时是渐变块 + 图标（仅本机的
  /// 歌单图标换成小锁，和详情页的头一个规矩）；有封面时小锁画在角上。
  Widget _cover(List<PlaylistItem> items) => ClipRRect(
        borderRadius: const BorderRadius.all(YxRadii.cover),
        child: PlaylistCover(
          trackIds: items.map((item) => item.trackId).nonNulls.toList(),
          icon: playlist.localOnly
              ? Icons.phonelink_lock_outlined
              : Icons.queue_music,
          size: _coverSize,
          locked: playlist.localOnly,
        ),
      );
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
          Text(context.tr('还没有歌单'), style: theme.textTheme.titleMedium),
          const SizedBox(height: 8),
          Text(
            context.tr('把常听的歌组织起来，一个歌单就是一种心情。'),
            style: theme.textTheme.bodyMedium
                ?.copyWith(color: YxColors.of(context).textSecondary),
          ),
        ],
      ),
    );
  }
}

/// 新建歌单的对话框：名字 + 同步开着时的「仅本机」复选框（design.md §19.14）。
/// 返回 null 表示取消。
Future<NewPlaylistAnswer?> promptNewPlaylist(BuildContext context,
    {required bool offerLocalOnly}) {
  return showDialog<NewPlaylistAnswer>(
    context: context,
    builder: (_) => _NewPlaylistDialog(offerLocalOnly: offerLocalOnly),
  );
}

class _NewPlaylistDialog extends StatefulWidget {
  const _NewPlaylistDialog({required this.offerLocalOnly});

  final bool offerLocalOnly;

  @override
  State<_NewPlaylistDialog> createState() => _NewPlaylistDialogState();
}

class _NewPlaylistDialogState extends State<_NewPlaylistDialog> {
  late final TextEditingController _controller = TextEditingController();
  bool _localOnly = false;

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  void _submit() =>
      Navigator.pop(context, (name: _controller.text, localOnly: _localOnly));

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: Text(context.tr('新建歌单')),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          TextField(
            controller: _controller,
            autofocus: true,
            decoration: InputDecoration(hintText: context.tr('歌单名称')),
            onSubmitted: (_) => _submit(),
          ),
          if (widget.offerLocalOnly)
            CheckboxListTile(
              value: _localOnly,
              onChanged: (v) => setState(() => _localOnly = v == true),
              controlAffinity: ListTileControlAffinity.leading,
              dense: true,
              contentPadding: EdgeInsets.zero,
              title: Text(context.tr('仅本机（不同步到其他设备）')),
            ),
        ],
      ),
      actions: [
        TextButton(
            onPressed: () => Navigator.pop(context),
            child: Text(context.tr('取消'))),
        FilledButton(onPressed: _submit, child: Text(context.tr('确定'))),
      ],
    );
  }
}

/// 重命名用的名字输入框。返回 null 表示取消。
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
        decoration: InputDecoration(hintText: context.tr('歌单名称')),
        onSubmitted: (value) => Navigator.pop(context, value),
      ),
      actions: [
        TextButton(
            onPressed: () => Navigator.pop(context),
            child: Text(context.tr('取消'))),
        FilledButton(
            onPressed: () => Navigator.pop(context, controller.text),
            child: Text(context.tr('确定'))),
      ],
    ),
  );
}
