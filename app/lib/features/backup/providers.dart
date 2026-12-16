// 备份 / 恢复（FR-6.5）的 Riverpod 层。平台对话框在 FileSelectorBackupFiles；
// 用例 override backupFilesProvider 换成临时文件。
import 'package:file_selector/file_selector.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:yinxia/l10n/yx_l10n.dart';

import '../library/providers.dart' show coreClientProvider;
import 'backup_repository.dart';

final backupFilesProvider =
    Provider<BackupFiles>((ref) => FileSelectorBackupFiles());

final backupRepositoryProvider = Provider<BackupRepository>(
  (ref) => BackupRepository(
      ref.watch(coreClientProvider), ref.watch(backupFilesProvider)),
);

/// 系统的保存 / 打开对话框。只认 .json。
class FileSelectorBackupFiles implements BackupFiles {
  static XTypeGroup get _json => XTypeGroup(
        label: yxTr('音匣备份（JSON）'),
        extensions: const ['json'],
        mimeTypes: const ['application/json'],
      );

  @override
  Future<String?> pickSavePath() async {
    final now = DateTime.now();
    final stamp =
        '${now.year}${_twoDigits(now.month)}${_twoDigits(now.day)}-${_twoDigits(now.hour)}${_twoDigits(now.minute)}';
    final loc = await getSaveLocation(
      suggestedName: 'yinxia-backup-$stamp.json',
      acceptedTypeGroups: [_json],
      confirmButtonText: yxTr('备份到这里'),
    );
    return loc?.path;
  }

  @override
  Future<String?> pickOpenPath() async {
    // file_selector 1.x 的 openFile 返回 XFile?（单个文件）。
    final file = await openFile(
      acceptedTypeGroups: [_json],
      confirmButtonText: yxTr('从这份备份恢复'),
    );
    return file?.path;
  }

  static String _twoDigits(int v) => v.toString().padLeft(2, '0');
}
