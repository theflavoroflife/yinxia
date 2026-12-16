// FR-6.5 备份 / 恢复（design.md §6.9）的 Dart 侧：核心收发 JSON 对象，文件由
// backup_files.dart 挑路径、由这里读写。合并规则在核心（backup/backup.cpp）：
// 不删现有数据，收藏 / 歌单走同步那套 LWW，历史去重追加，进度 LWW。
import 'dart:convert';
import 'dart:io';

import 'package:yinxia/l10n/yx_l10n.dart';

import '../../core/atomic_file.dart' show renameOverSync;
import '../../core/core_client.dart';
import '../../core/ffi/core_methods.dart';

/// 一次导入的账（核心 backup.import 的返回）。
class BackupReport {
  const BackupReport({
    required this.favorites,
    required this.playlists,
    required this.items,
    required this.history,
    required this.playStates,
    required this.applied,
    required this.stale,
    required this.duplicate,
    required this.unresolved,
    required this.failed,
    required this.historyAdded,
    required this.playStatesApplied,
    this.error,
  });

  factory BackupReport.fromJson(Map<String, dynamic> j) => BackupReport(
        favorites: j['favorites'] as int? ?? 0,
        playlists: j['playlists'] as int? ?? 0,
        items: j['items'] as int? ?? 0,
        history: j['history'] as int? ?? 0,
        playStates: j['playStates'] as int? ?? 0,
        applied: j['applied'] as int? ?? 0,
        stale: j['stale'] as int? ?? 0,
        duplicate: j['duplicate'] as int? ?? 0,
        unresolved: j['unresolved'] as int? ?? 0,
        failed: j['failed'] as int? ?? 0,
        historyAdded: j['historyAdded'] as int? ?? 0,
        playStatesApplied: j['playStatesApplied'] as int? ?? 0,
        error: j['error'] as String?,
      );

  final int favorites;
  final int playlists;
  final int items;
  final int history;
  final int playStates;
  final int applied;
  final int stale;
  final int duplicate;
  final int unresolved;
  final int failed;
  final int historyAdded;
  final int playStatesApplied;
  final String? error;

  /// 给 SnackBar 的一句话。
  String summary() {
    if (applied + historyAdded + playStatesApplied == 0 && failed == 0) {
      return yxTr('备份里的东西本机都已经有（或更新）了，没有改动。');
    }
    return [
      yxTr('导入 {n} 条', {'n': applied + historyAdded + playStatesApplied}),
      if (unresolved > 0) yxTr('{n} 条等本机曲库出现对应曲目后再补', {'n': unresolved}),
      if (failed > 0)
        error != null
            ? yxTr('{n} 条失败（{error}）', {'n': failed, 'error': error})
            : yxTr('{n} 条失败', {'n': failed}),
    ].join(yxTr('，'));
  }
}

/// 挑文件路径的那一步（平台对话框）。抽成接口给用例换成临时文件。
abstract class BackupFiles {
  /// 返回 null = 用户取消。
  Future<String?> pickSavePath();
  Future<String?> pickOpenPath();
}

class BackupRepository {
  BackupRepository(this._core, this._files);

  final CoreClient _core;
  final BackupFiles _files;

  /// 当前库的备份对象（exportBackup 的形状）。
  Future<Map<String, dynamic>> exportData() async {
    final data = await _core.call(CoreMethods.backupExport);
    return data;
  }

  /// 导出到用户选的位置；返回路径，取消返回 null。
  Future<String?> exportToFile() async {
    final path = await _files.pickSavePath();
    if (path == null) return null;
    final data = await exportData();
    // 同步写 + tmp + rename（§15.7 陷阱 4 那套）：备份文件写一半不该留。
    final tmp = File('$path.tmp');
    tmp.writeAsStringSync(const JsonEncoder.withIndent('  ').convert(data));
    renameOverSync(tmp, File(path));
    return path;
  }

  /// 从用户选的文件导入；取消返回 null。
  Future<BackupReport?> importFromFile() async {
    final path = await _files.pickOpenPath();
    if (path == null) return null;
    final text = File(path).readAsStringSync();
    final Object? decoded;
    try {
      decoded = jsonDecode(text);
    } on FormatException {
      throw BackupFormatException(yxTr('这个文件不是合法的 JSON。'));
    }
    if (decoded is! Map<String, dynamic>) {
      throw BackupFormatException(yxTr('这个文件的结构不像音匣的备份。'));
    }
    final data =
        await _core.call(CoreMethods.backupImport, {'backup': decoded});
    return BackupReport.fromJson(data);
  }
}

/// 选中的文件不是备份。message 直接给用户看。
class BackupFormatException implements Exception {
  const BackupFormatException(this.message);
  final String message;

  @override
  String toString() => message;
}
