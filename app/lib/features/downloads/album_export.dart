// FR-3.8「导出到系统可见目录」：把下载页一个专辑组里已下好的文件拷出去。
// 唱盘页「下载」存下的曲库文件（saved_downloads.dart）没有任务记录，由
// [exportSavedDownloads] 走同一条链路拷出去。
//
// 下载目录在 Android 上是 App 私有目录（design.md §18.8），别的播放器、
// 文件管理器、电脑连线都看不见；Windows 上虽然默认就在「音乐」下面，用户
// 也常想拷到移动硬盘 / 另一个库里。于是两条路：
//  · 桌面：选一个目录，拷到 `<目录>/<艺术家>/<专辑>/`，许可 sidecar
//    （`<文件名>.license.json`，§6.5）跟着走——CC-BY 的署名信息不能丢；
//  · Android：经 MediaStore 写进公共 `Music/Yinxia/<艺术家>/<专辑>/`
//    （原生 StorageBridge.exportToMusic，§18.12），系统媒体库立刻可见。
//    MediaStore 的音频集合不收 json，sidecar 不跟（标签里本来就有版权字段）。
//  · iOS：下载目录本来就在「文件」App 里（我的 iPhone → 音匣 → Music，design.md
//    §20.2），没有「再拷一份到别处」这一步——下载页不出导出按钮，provider 抛
//    ExportTargetUnavailable 说清楚歌在哪。
//
// 拷贝是**复制不是移动**：下载页的记录、库里的曲目都还指着原文件。
// 目标已有同名同大小的文件算「已存在」跳过（重复导出不产生 `(1)` 副本）。
library;

import 'dart:io';

import 'package:file_selector/file_selector.dart';
import 'package:flutter/services.dart' show PlatformException;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:yinxia/l10n/yx_l10n.dart';

import '../../core/models/download.dart';
import '../../platform/android_storage.dart';
import '../../platform/ios_files.dart';
import '../../platform/yx_platform.dart';
import 'album_groups.dart';
import 'saved_downloads.dart';

/// 一次导出的账。
class ExportResult {
  const ExportResult({
    required this.exported,
    required this.skipped,
    required this.failed,
    this.firstError,
  });

  /// 新拷过去的曲目数（不含 sidecar）。
  final int exported;

  /// 目标已有同名同大小的文件、没拷的曲目数。
  final int skipped;

  /// 拷失败的曲目数（源文件不在了、目标不可写……）。
  final int failed;

  /// 第一条失败的原因，给 SnackBar 用。
  final String? firstError;
}

/// 把一个文件放到「导出根下的 [relativeDir]/[fileName]」。实现决定根在哪：
/// 桌面是用户选的目录，Android 是公共 Music/Yinxia。
abstract class AlbumExportTarget {
  /// 返回 false = 目标已有同名同大小的文件，跳过了。失败抛异常。
  Future<bool> put(File source, String relativeDir, String fileName);

  /// 许可 sidecar 跟不跟着走（见文件头）。
  bool get copiesSidecars;
}

/// 文件名 / 目录名里 Windows 和 Android（FAT 系的 SD 卡）都不收的字符换成
/// `_`，去掉尾部的点和空格（Windows 会静默吃掉，导致「目录明明建了却找不到」）。
/// 空名给 [fallback]。
String safePathSegment(String name, String fallback) {
  final cleaned = name
      .replaceAll(RegExp(r'[<>:"/\\|?*\x00-\x1F]'), '_')
      .replaceAll(RegExp(r'[. ]+$'), '')
      .trim();
  if (cleaned.isEmpty || cleaned == '..') return fallback;
  return cleaned;
}

/// `艺术家/专辑` 两级目录，名字经 [safePathSegment]，空的兜底。
String _relativeDir(String artist, String album) =>
    '${safePathSegment(artist, yxTr('未知艺术家'))}/'
    '${safePathSegment(album, yxTr('未知专辑'))}';

/// 导出 [album] 里所有已完成的任务。逐首拷，一首失败不影响其他。
Future<ExportResult> exportAlbum(
        DownloadAlbum album, AlbumExportTarget target) =>
    _exportFiles(
      [
        for (final task in album.tasks)
          if (task.state == DownloadState.done && task.filePath != null)
            (File(task.filePath!), _relativeDir(album.artist, album.album)),
      ],
      target,
    );

/// 导出唱盘页「下载」存下的文件（saved_downloads.dart）。规则同 [exportAlbum]：
/// 复制不是移动，按 艺术家/专辑 分目录，目标已有同名同大小的跳过；账上
/// 的文件不在了记失败，其余照拷。
Future<ExportResult> exportSavedDownloads(
        Iterable<SavedDownload> items, AlbumExportTarget target) =>
    _exportFiles(
      [
        for (final item in items)
          (File(item.path), _relativeDir(item.artist, item.album)),
      ],
      target,
    );

Future<ExportResult> _exportFiles(
    List<(File, String)> files, AlbumExportTarget target) async {
  var exported = 0;
  var skipped = 0;
  var failed = 0;
  String? firstError;
  for (final (source, relativeDir) in files) {
    final path = source.path;
    final name = source.uri.pathSegments.last;
    try {
      if (!source.existsSync()) {
        throw FileSystemException(yxTr('源文件不在了'), path);
      }
      if (await target.put(source, relativeDir, name)) {
        exported++;
      } else {
        skipped++;
      }
      if (target.copiesSidecars) {
        final sidecar = File('$path.license.json');
        // sidecar 拷不过去不算这首失败：音频已经到位了。
        if (sidecar.existsSync()) {
          try {
            await target.put(sidecar, relativeDir, '$name.license.json');
          } on Object {
            // 见上。
          }
        }
      }
    } on Object catch (e) {
      failed++;
      firstError ??= switch (e) {
        FileSystemException() => '${e.message}：${e.path ?? name}',
        PlatformException() => e.message ?? e.code,
        _ => '$e',
      };
    }
  }
  return ExportResult(
    exported: exported,
    skipped: skipped,
    failed: failed,
    firstError: firstError,
  );
}

/// Android：经原生 MediaStore 拷进公共 `Music/Yinxia`（§18.12）。
class AndroidMusicExportTarget implements AlbumExportTarget {
  AndroidMusicExportTarget(this.storage);

  final AndroidStorage storage;

  /// MediaStore 的音频集合不收 json（见文件头）。
  @override
  bool get copiesSidecars => false;

  @override
  Future<bool> put(File source, String relativeDir, String fileName) =>
      storage.exportToMusic(source.path, relativeDir, fileName);
}

/// 「选一个导出目标」：桌面弹目录选择器，Android 先要写权限再给公共
/// Music。null = 用户取消；[ExportTargetUnavailable] = 权限被拒。用例
/// override 成直接给一个临时目录（目录选择器在测试里弹不出来）。
final albumExportTargetProvider =
    Provider<Future<AlbumExportTarget?> Function()>((ref) {
  if (YxPlatform.isAndroid) {
    final storage = ref.read(androidStorageProvider);
    return () async {
      if (!await storage.requestExportPermission()) {
        throw ExportTargetUnavailable(
            yxTr('没有写入存储的权限，导不出去。可以到系统设置 → 应用 → 音匣 → 权限里打开。'));
      }
      return AndroidMusicExportTarget(storage);
    };
  }
  if (YxPlatform.isIOS) {
    // iPhone 上下载目录本身就在「文件」App 里（我的 iPhone → 音匣 → Music），
    // 歌从那儿直接能拿走，没有「再拷一份到别处」这一步；下载页的导出按钮在
    // iOS 上不出（design.md §20.2）。分享面板（存到「文件」、发微信）是阶段 2 的事。
    // 走到这里说明有入口漏了藏：给一句说得清楚的话，别去弹 iOS 上没有的目录选择器。
    return () async => throw ExportTargetUnavailable(
          yxTr('iPhone 上下载的歌在{path} 里，从那里可以直接转发。', {'path': iosMusicInFiles}),
        );
  }
  return () async {
    final dir = await getDirectoryPath(confirmButtonText: yxTr('导出到这里'));
    return dir == null ? null : DirectoryExportTarget(dir);
  };
});

/// 导出目标拿不到（权限被拒）：[message] 直接给用户看。
class ExportTargetUnavailable implements Exception {
  const ExportTargetUnavailable(this.message);
  final String message;

  @override
  String toString() => message;
}

/// 桌面：拷到 [root] 下。
class DirectoryExportTarget implements AlbumExportTarget {
  DirectoryExportTarget(this.root);

  final String root;

  @override
  bool get copiesSidecars => true;

  @override
  Future<bool> put(File source, String relativeDir, String fileName) async {
    final sep = YxPlatform.pathSeparator;
    final dir = Directory('$root$sep${relativeDir.replaceAll('/', sep)}');
    final dest = File('${dir.path}$sep$fileName');
    if (dest.existsSync() && dest.lengthSync() == source.lengthSync()) {
      return false;
    }
    await dir.create(recursive: true);
    // 先拷到 .part 再改名：拷一半被打断不会留下一个「看着完整」的坏文件，
    // 下次导出也不会因为同大小判断把它当成已存在。
    final part = File('${dest.path}.part');
    await source.copy(part.path);
    await part.rename(dest.path);
    return true;
  }
}
