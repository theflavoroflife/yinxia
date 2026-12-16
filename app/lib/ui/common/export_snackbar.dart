// 「导出」（FR-3.8）在界面上的那套提示：拿目标（桌面弹目录选择器 / Android
// 要写权限）→「正在导出」→ 按账报结果。下载页的专辑组、已保存的曲目和唱盘页
// 下载后的「导出」动作共用；拷贝规则本身在 features/downloads/album_export.dart。
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:yinxia/l10n/yx_l10n.dart';

import '../../features/downloads/album_export.dart';

/// 跑一次导出，过程和结果都用 SnackBar 说出来（[subject] 是「正在导出」后面
/// 的那半句，如「「专辑名」」「 3 首」）。返回 false = 用户取消了目录选择，
/// 什么都没发生。
Future<bool> exportWithSnackBars(
  ScaffoldMessengerState messenger,
  WidgetRef ref, {
  required String subject,
  required Future<ExportResult> Function(AlbumExportTarget target) run,
  String? emptyHint,
}) async {
  final AlbumExportTarget? target;
  try {
    target = await ref.read(albumExportTargetProvider)();
  } on ExportTargetUnavailable catch (e) {
    if (messenger.mounted) {
      messenger.showSnackBar(SnackBar(content: Text(e.message)));
    }
    return true;
  }
  if (target == null) return false;
  // SnackBar 是排队播的：上一次的报账还挂着时，这次的过程提示得排到它
  // 超时之后。先清场，这次的提示立刻上屏。
  messenger.clearSnackBars();
  messenger.showSnackBar(
      SnackBar(content: Text(yxTr('正在导出{subject}…', {'subject': subject}))));
  final result = await run(target);
  if (!messenger.mounted) return true;
  // 同理用 clearSnackBars 而不是 hideCurrentSnackBar：导出很快结束时过程
  // 提示可能还在队列里（上一条报账在退场），hide 掉的是上一条，结果会被
  // 过程提示挡着等它超时。
  messenger.clearSnackBars();
  final where =
      target is DirectoryExportTarget ? target.root : yxTr('系统「音乐/Yinxia」');
  messenger.showSnackBar(SnackBar(
      content: Text(exportResultText(result, where, emptyHint: emptyHint))));
  return true;
}

/// 导出结果的一句话：导出几首、几首已在目标里、几首失败及首条原因。
/// [emptyHint] 是一个文件都没轮到时的话（专辑组里没有已下好的任务）。
String exportResultText(ExportResult result, String where,
    {String? emptyHint}) {
  final hint = emptyHint ?? yxTr('这个专辑还没有下好的文件');
  return [
    if (result.exported > 0)
      yxTr(
          '已导出 {count} 首到 {where}', {'count': result.exported, 'where': where}),
    if (result.skipped > 0) yxTr('{count} 首已在目标里', {'count': result.skipped}),
    if (result.failed > 0)
      yxTr('{count} 首失败（{reason}）', {
        'count': result.failed,
        'reason': result.firstError ?? yxTr('未知原因'),
      }),
    if (result.exported + result.skipped + result.failed == 0) hint,
  ].join(yxTr('，'));
}
