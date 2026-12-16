// 原生那一支：启动时的崩溃提示（§7.4）和退进程。2026-12-14 从 app_shell.dart
// 原样挪过来（design.md §23.8 第 5 步）。
import 'dart:io' show exit;

import 'package:material_ui/material_ui.dart';
import 'package:yinxia/l10n/yx_l10n.dart';

import '../../features/settings/diagnostics.dart';
import '../../platform/yx_platform.dart';
import '../common/actions.dart';

/// 这个平台能不能退进程：网页关不掉标签页，Ctrl+Q 只在原生上有。
const kAppCanQuit = true;

/// 退进程（Ctrl+Q、托盘菜单「退出」的最后一步）。收尾由调用方先做完。
void exitProcess() => exit(0);

/// appInfo 回话了：有没提示过的崩溃记录就弹「上次似乎异常退出了」（§7.4）。
/// dataDir 从核心来（main 传给它的就是真目录，§8.1），不自己再猜一遍。
/// [context] 是壳的：导出日志那一步要隔着弹窗再用它。
void maybeShowCrashPrompt(BuildContext context, Map<String, dynamic> info) {
  final dataDir = info['dataDir']?.toString() ?? '';
  if (dataDir.isEmpty) return;
  final names = previousCrashes('$dataDir${YxPlatform.pathSeparator}crash');
  if (names.isEmpty) return;
  // appInfo 是异步到的（晚于首帧也常见）：弹窗别跟 build 抢帧。
  WidgetsBinding.instance.addPostFrameCallback((_) {
    if (context.mounted) _showCrashPrompt(context, dataDir, names);
  });
}

/// 「上次似乎异常退出了」引导（§7.4）。两个按钮都先记账再干活：看过
/// 这个提示就算处理过了（选目录时取消也一样）——文件本身还在
/// crash\ 里，设置页想导随时还能导。
void _showCrashPrompt(
    BuildContext context, String dataDir, List<String> names) {
  final crashDir = '$dataDir${YxPlatform.pathSeparator}crash';
  showDialog<void>(
    context: context,
    builder: (dialogContext) => AlertDialog(
      title: Text(dialogContext.tr('上次似乎异常退出了')),
      content: Text(
        dialogContext.tr(
          '留有 {count} 份崩溃记录。遇到问题的话，导出发回来能帮着排障；'
          '不需要就忽略。',
          {'count': names.length},
        ),
      ),
      actions: [
        TextButton(
          onPressed: () {
            acknowledgeCrashes(crashDir, names);
            Navigator.pop(dialogContext);
          },
          child: Text(dialogContext.tr('知道了')),
        ),
        FilledButton.tonal(
          onPressed: () async {
            acknowledgeCrashes(crashDir, names);
            Navigator.pop(dialogContext);
            // 弹窗先关再导：SnackBar 在弹窗底下看着糟；context 用壳的
            // （dialog 的 context 关了就 unmounted）。
            await exportDiagnostics(context, dataDir);
          },
          child: Text(dialogContext.tr('导出日志…')),
        ),
      ],
    ),
  );
}
