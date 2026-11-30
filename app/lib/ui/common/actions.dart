// 跨页共用的用户动作。两件：添加音乐目录（§7.4 首启引导的入口、
// 设置页的「添加音乐文件夹」、壳的 Ctrl+O §7.5 是同一件事——选目录、
// 加根、开扫，错误上一条 SnackBar）和导出诊断文件（§7.2 设置页的日志
// 卡、§7.4 启动崩溃提示是同一件事——选目录、exportLogs、SnackBar 报数）。
import 'dart:io';

import 'package:file_selector/file_selector.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../features/library/providers.dart';
import '../../features/settings/diagnostics.dart';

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

/// 选个目录把诊断文件导出去（logs\ + crash\，见 diagnostics.dart）。
/// 用户取消静默返回。返回实际拷出的文件数——调用方想引导后续动作
/// （比如「还没日志可导」换个说法）时用得上，不想用就忽略。
Future<int> exportDiagnostics(BuildContext context, String dataDir) async {
  final dest = await getDirectoryPath(confirmButtonText: '导出到这里');
  if (dest == null) return 0; // 用户取消。
  final sep = Platform.pathSeparator;
  final files = await exportLogs(
    logsDir: '$dataDir${sep}logs',
    crashDir: '$dataDir${sep}crash',
    destDir: dest,
  );
  if (context.mounted) {
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(
      content: Text(files.isEmpty
          ? '还没有可导出的日志文件。'
          : '已导出 ${files.length} 个文件到「$dest」。'),
    ));
  }
  return files.length;
}
