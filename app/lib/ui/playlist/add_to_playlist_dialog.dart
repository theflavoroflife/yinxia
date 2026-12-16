// 歌曲行的 ⋯ 菜单里「加入歌单」的对话框：现有歌单列表 + 新建。
// 放在 ui/playlist 下而不是 features/：它是纯 UI 协调（弹窗、路由、
// SnackBar），数据动作都借 playlistRepositoryProvider。
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:yinxia/l10n/yx_l10n.dart';

import '../../features/playlist/providers.dart';

/// 把 [trackIds]（一首或多首，多选时的右键菜单）加进某个歌单。用户取消
/// 返回 false。
Future<bool> showAddToPlaylistDialog(
    BuildContext context, WidgetRef ref, List<String> trackIds) async {
  final repo = ref.read(playlistRepositoryProvider);
  final scaffold = ScaffoldMessenger.of(context);
  List<dynamic> playlists;
  try {
    playlists = await repo.list();
  } on Object catch (e) {
    scaffold.showSnackBar(
        SnackBar(content: Text(yxTr('歌单读不出来：{error}', {'error': e}))));
    return false;
  }
  if (!context.mounted) return false;

  final choice = await showDialog<_PlaylistChoice>(
    context: context,
    builder: (context) => SimpleDialog(
      title: Text(context.tr('加入歌单')),
      children: [
        for (final p in playlists)
          SimpleDialogOption(
            onPressed: () => Navigator.pop(
                context, _PlaylistChoice.existing(p.id as String)),
            child: Text(p.name as String,
                maxLines: 1, overflow: TextOverflow.ellipsis),
          ),
        const Divider(height: 1),
        SimpleDialogOption(
          onPressed: () =>
              Navigator.pop(context, const _PlaylistChoice.newOne()),
          child: Text(context.tr('新建歌单…'),
              style: TextStyle(color: Theme.of(context).colorScheme.primary)),
        ),
      ],
    ),
  );
  if (choice == null) return false; // 取消。

  String playlistId;
  if (choice.isNew) {
    if (!context.mounted) return false;
    final name = await _promptPlaylistName(context);
    if (name == null || name.trim().isEmpty) return false;
    try {
      playlistId = await repo.create(name.trim());
    } on Object catch (e) {
      scaffold.showSnackBar(
          SnackBar(content: Text(yxTr('建不了：{error}', {'error': e}))));
      return false;
    }
  } else {
    playlistId = choice.playlistId;
  }

  try {
    await repo.addItems(playlistId, trackIds);
    // 注意核心的 addItem 是纯 INSERT、不查重（repo_playlists.cpp）：同一首
    // 重复加入会出现两条。歌单允许重复和「重复点加」不是一回事——对话框
    // 层面先不预读每个歌单的内容做过滤，把这个交互留给播放栏时代再打磨。
    ref.invalidate(playlistsProvider);
    return true;
  } on Object catch (e) {
    scaffold.showSnackBar(
        SnackBar(content: Text(yxTr('加不进去：{error}', {'error': e}))));
    return false;
  }
}

class _PlaylistChoice {
  const _PlaylistChoice.existing(this.playlistId) : isNew = false;
  const _PlaylistChoice.newOne()
      : isNew = true,
        playlistId = '';
  final bool isNew;
  final String playlistId;
}

Future<String?> _promptPlaylistName(BuildContext context) {
  final controller = TextEditingController();
  return showDialog<String>(
    context: context,
    builder: (context) => AlertDialog(
      title: Text(context.tr('新建歌单')),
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
