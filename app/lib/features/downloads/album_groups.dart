// §7.2 下载页「按专辑删除 / 存储占用」的分组模型。
//
// 分组键是 [DownloadTask.artist]/[DownloadTask.album] 的**原始字符串**——
// 和核心 `download.removeAlbum` 的匹配键（downloads 表里的列）同一份：落盘
// 时的「未知艺术家/未知专辑」兜底只改路径，不回写列。展示名才做兜底。
// 两边各写一份分组规则的代价就是「页面上看到的组」和「删掉的组」对不上，
// 所以核心侧的键注释和这里的注释互相指认，改任何一边都要带着另一边。
//
// 纯 Dart + dart:io（stat 一下文件大小），不碰 FFI，不碰 widget——单测在
// app/test/features/downloads/album_groups_test.dart。
library;

import 'dart:io';

import 'package:yinxia/l10n/yx_l10n.dart';

import '../../core/models/download.dart';

/// 下载页的一组同专辑任务。
class DownloadAlbum {
  DownloadAlbum({
    required this.artist,
    required this.album,
    required List<DownloadTask> tasks,
  }) : _tasks = tasks;

  /// 分组键（原始字符串，可能为空），传给 [DownloadRepository.removeAlbum]。
  final String artist;
  final String album;

  final List<DownloadTask> _tasks;
  List<DownloadTask> get tasks => List.unmodifiable(_tasks);

  /// 展示名：空专辑归到「未知专辑」（和核心落盘规则的兜底一致）。
  String get name => album.isEmpty ? yxTr('未知专辑') : album;

  /// 展示用艺术家名，兜底同上。
  String get artistLabel => artist.isEmpty ? yxTr('未知艺术家') : artist;

  /// 已完成的任务数——「删除 X 个文件」那个 X。
  int get doneCount =>
      _tasks.where((t) => t.state == DownloadState.done).length;

  /// 已完成文件在盘上实际占的字节（存储占用）。stat 而不是把
  /// [DownloadTask.bytesDone] 加起来：标签写回会让文件比下载字节数大一截
  /// （§6.5 的 ID3 头），sidecar 更是一开始就没算进去；用户看这个数是为了
  /// 决定「删掉能腾多少」，必须是盘上的真数。文件不在了算 0——删不动和
  /// 已删的都不许虚报。半截的 `.part` 不计：路径核心才拼得出（ Dart 侧拿不到
  /// filePath 的行根本无从 stat），而且它是瞬态的。
  ///
  /// 每个分组实例只 stat 一次（late final）：头部 widget 每次重绘都来读，
  /// 而下载页跑着时 250ms 就重绘一回——同步 stat 不该跟着帧走。分组实例
  /// 跟着 list 结果走（下载页按列表身份缓存分组），等于每次加载算一次。
  late final int usageBytes = _statUsage();

  int _statUsage() {
    var total = 0;
    for (final t in _tasks) {
      final path = t.filePath;
      if (path == null || t.state != DownloadState.done) continue;
      try {
        total += File(path).lengthSync();
      } on FileSystemException {
        // 刚被删/被占用：算 0，见上。
      }
    }
    return total;
  }
}

/// 按专辑分组。组序 = 该组第一条任务在 [tasks] 里的位置（列表本身是最近
/// 入队在前），组内保持原顺序。空列表 → 空表。
List<DownloadAlbum> groupDownloads(List<DownloadTask> tasks) {
  final groups = <(String, String), List<DownloadTask>>{};
  final order = <(String, String)>[];
  for (final t in tasks) {
    final key = (t.artist, t.album);
    final existing = groups[key];
    if (existing != null) {
      existing.add(t);
    } else {
      groups[key] = [t];
      order.add(key);
    }
  }
  return [
    for (final key in order)
      DownloadAlbum(artist: key.$1, album: key.$2, tasks: groups[key]!),
  ];
}
