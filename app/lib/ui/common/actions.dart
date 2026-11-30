// 跨页共用的用户动作。两件：添加音乐目录（§7.4 首启引导的入口、
// 设置页的「添加音乐文件夹」、壳的 Ctrl+O §7.5 是同一件事——选目录、
// 加根、开扫，错误上一条 SnackBar）和导出诊断文件（§7.2 设置页的日志
// 卡、§7.4 启动崩溃提示是同一件事——选目录、exportLogs、SnackBar 报数）。
import 'dart:io';

import 'package:file_selector/file_selector.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../features/library/providers.dart';
import '../../features/settings/diagnostics.dart';
import '../../platform/android_storage.dart';

/// 选一个目录加入音乐库并开扫。用户取消（没选目录）静默返回。
/// Android 上走 SAF 选择器 + 音频权限（§18.8），桌面走 file_selector。
Future<void> addMusicFolder(BuildContext context, WidgetRef ref) async {
  void say(String text) {
    if (context.mounted) {
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(text)));
    }
  }

  String? path;
  if (Platform.isAndroid) {
    try {
      switch (await ref.read(androidStorageProvider).pickMusicFolder()) {
        case FolderPicked(path: final picked):
          path = picked;
        case FolderPickRejected(:final message):
          say(message);
          return;
        case FolderPickCancelled():
          return;
      }
    } on PlatformException catch (e) {
      say('打不开文件夹选择器：${e.message ?? e.code}');
      return;
    }
  } else {
    path = await getDirectoryPath(confirmButtonText: '加入音乐库');
  }
  if (path == null) return;
  try {
    await ref.read(libraryRepositoryProvider).addRoot(path);
    await ref.read(libraryRepositoryProvider).startScan();
  } on Object catch (e) {
    say('加不进来：$e');
  }
}

/// 选个目录把诊断文件导出去（logs\ + crash\，见 diagnostics.dart）。
/// 用户取消静默返回。返回实际拷出的文件数——调用方想引导后续动作
/// （比如「还没日志可导」换个说法）时用得上，不想用就忽略。
Future<int> exportDiagnostics(BuildContext context, String dataDir) async {
  if (Platform.isAndroid) return _shareDiagnostics(context, dataDir);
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
      content: Text(
          files.isEmpty ? '还没有可导出的日志文件。' : '已导出 ${files.length} 个文件到「$dest」。'),
    ));
  }
  return files.length;
}

/// Android 版的导出：手机上没有「选个目录拷过去」，日志在 App 私有目录里
/// 用户也够不着。先拷进 `<dataDir>/log-export`（每次清空重来，FileProvider
/// 只开放这一个目录，见 res/xml/share_paths.xml），再弹系统分享面板——
/// 发微信、发邮件、存网盘都由用户挑。
Future<int> _shareDiagnostics(BuildContext context, String dataDir) async {
  final staging = Directory('$dataDir/log-export');
  if (staging.existsSync()) staging.deleteSync(recursive: true);
  final files = await exportLogs(
    logsDir: '$dataDir/logs',
    crashDir: '$dataDir/crash',
    destDir: staging.path,
  );
  if (files.isEmpty) {
    if (context.mounted) {
      ScaffoldMessenger.of(context)
          .showSnackBar(const SnackBar(content: Text('还没有可导出的日志文件。')));
    }
    return 0;
  }
  try {
    await AndroidStorage().shareFiles(
      [for (final f in files) '${staging.path}/$f'],
      title: '音匣日志',
    );
  } on PlatformException catch (e) {
    if (context.mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('分享不出去：${e.message ?? e.code}')));
    }
    return 0;
  }
  return files.length;
}
