// 跨页共用的用户动作。目前一件：添加音乐目录（§7.4 首启引导的入口、
// 设置页的「添加音乐文件夹」、壳的 Ctrl+O §7.5 是同一件事——选目录、
// 加根、开扫，错误上一条 SnackBar）。
import 'package:file_selector/file_selector.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../features/library/providers.dart';

/// 选一个目录加入音乐库并开扫。用户取消（没选目录）静默返回。
Future<void> addMusicFolder(BuildContext context, WidgetRef ref) async {
  final path = await getDirectoryPath(confirmButtonText: '加入音乐库');
  if (path == null) return;
  try {
    await ref.read(libraryRepositoryProvider).addRoot(path);
    await ref.read(libraryRepositoryProvider).startScan();
  } on Object catch (e) {
    if (context.mounted) {
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text('加不进来：$e')));
    }
  }
}
