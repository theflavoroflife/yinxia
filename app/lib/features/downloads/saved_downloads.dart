// 唱盘页「下载」（§7.1，FR-7.6 单首「下载到本机」）存下来的文件的账本。
//
// 在线曲源的下载走核心队列，`downloads` 表里有任务记录，下载页按它分组、
// 导出（§7.2 / §18.12）。曲库里的远程曲目走 LibraryTrackDownload 直接落盘，
// 核心不知道这件事——Android 上下载目录又是 App 私有的（§18.8），于是
// 「提示下载成功，下载页里没有、文件管理器里也找不到」。这里给这类文件记
// 一笔账（`<数据目录>/saved-downloads.json`），下载页据此列出它们并接到
// 现成的导出链路（album_export.dart）上。
//
// 刻意不往核心 `downloads` 表里塞记录：那张表的任务带着 URL、断点续传、
// 标签写回那一整套状态机，一条「看着已完成、核心其实没下过」的记录会在
// resume / removeAlbum 里被当成自己的任务处理。
//
// 纯 Dart + dart:io，不碰 FFI。单测在
// app/test/features/downloads/saved_downloads_test.dart。
library;

import 'dart:convert';
import 'dart:io';

import '../../core/atomic_file.dart' show renameOverSync;
import '../../core/models/json.dart';
import '../../core/paths.dart' show rebaseAbsolutePath;

/// 一笔账：某个曲目的原文件被存到了 [path]。
class SavedDownload {
  const SavedDownload({
    required this.trackId,
    required this.rootId,
    required this.title,
    required this.artist,
    required this.album,
    required this.path,
    required this.bytes,
    required this.savedAt,
  });

  factory SavedDownload.fromJson(Map<String, dynamic> json) => SavedDownload(
        trackId: asString(json['trackId']),
        rootId: asString(json['rootId']),
        title: asString(json['title']),
        artist: asString(json['artist']),
        album: asString(json['album']),
        path: asString(json['path']),
        bytes: asInt(json['bytes']),
        savedAt: asInt(json['savedAt']),
      );

  /// 曲目 id（§5.1）。同一曲目只留最新的一笔：删了再下、换了下载目录，
  /// 账跟着文件走。
  final String trackId;
  final String rootId;

  /// 标题 / 艺术家 / 专辑取自曲库里的那条曲目；空的艺术家、专辑在导出时
  /// 兜底成「未知艺术家 / 未知专辑」（和专辑组同一条规则）。
  final String title;
  final String artist;
  final String album;

  /// 落盘的绝对路径。
  final String path;

  /// 落盘时的文件大小，只用来显示。
  final int bytes;

  /// 落盘时间，Unix 毫秒。
  final int savedAt;

  Map<String, dynamic> toJson() => {
        'trackId': trackId,
        'rootId': rootId,
        'title': title,
        'artist': artist,
        'album': album,
        'path': path,
        'bytes': bytes,
        'savedAt': savedAt,
      };

  /// 文件还在不在。同步 stat——用户会在文件管理器里手工删，下载目录也可能
  /// 在没插的盘上；别在 build 里逐帧调它，调用方按列表身份缓存。
  bool get exists => File(path).existsSync();

  @override
  String toString() => 'SavedDownload($title, $path)';
}

/// 账本：内存里的列表 + 一个 JSON 文件。
///
/// 文件放在**数据目录**而不是下载目录里：下载目录可能是同步到 NAS 的库根，
/// 别往里塞 App 自己的状态文件；换下载目录时旧账也不断。文件不存在 /
/// 写坏了当空账本，下一次写盘把它修回来。
///
/// IO 用同步接口（AppConfig.save 同款理由）：真异步 IO 在 testWidgets 的
/// FakeAsync 里永远悬着（§15.7 陷阱 4），下载页的用例就没法断言「删了
/// 行就没了」。文件就几 KB。
class SavedDownloadStore {
  SavedDownloadStore(this._locate);

  /// 账本文件在哪。异步的是目录（数据目录要问核心的 app.info，providers.dart）。
  final Future<File> Function() _locate;

  /// null = 还没从盘上读过。
  List<SavedDownload>? _items;

  /// 所有读写排在这一条链上：唱盘页连点两首的下载、下载页同时删两条，
  /// 不会互相覆盖对方刚写的那一版。
  Future<void> _tail = Future<void>.value();

  /// 账上的全部条目，最近存下的在前。
  Future<List<SavedDownload>> all() => _serial(() async {
        await _load();
        return List.unmodifiable(_items!.reversed);
      });

  Future<SavedDownload?> find(String trackId) => _serial(() async {
        await _load();
        for (final item in _items!) {
          if (item.trackId == trackId) return item;
        }
        return null;
      });

  /// 记一笔；同一曲目已有账就替换掉。
  Future<void> put(SavedDownload item) => _serial(() async {
        await _load();
        _items = [
          for (final existing in _items!)
            if (existing.trackId != item.trackId) existing,
          item,
        ];
        await _persist();
      });

  /// 销一笔。返回账上有没有这么一笔（没有就不写盘）。
  Future<bool> remove(String trackId) => _serial(() async {
        await _load();
        final remaining = [
          for (final existing in _items!)
            if (existing.trackId != trackId) existing,
        ];
        if (remaining.length == _items!.length) return false;
        _items = remaining;
        await _persist();
        return true;
      });

  /// design.md §20.5：iOS 重装后 App 容器换目录名，把账上的绝对路径从 [from]
  /// 之下搬到 [to] 之下。返回改了几笔；一笔没改就不写盘。
  Future<int> rebasePaths(String from, String to) => _serial(() async {
        await _load();
        final items = <SavedDownload>[];
        var changed = 0;
        for (final item in _items!) {
          final path = rebaseAbsolutePath(item.path, from, to);
          if (path == item.path) {
            items.add(item);
            continue;
          }
          changed++;
          items.add(SavedDownload(
            trackId: item.trackId,
            rootId: item.rootId,
            title: item.title,
            artist: item.artist,
            album: item.album,
            path: path,
            bytes: item.bytes,
            savedAt: item.savedAt,
          ));
        }
        if (changed > 0) {
          _items = items;
          await _persist();
        }
        return changed;
      });

  Future<void> _load() async {
    if (_items != null) return;
    _items = <SavedDownload>[];
    try {
      final decoded = jsonDecode((await _locate()).readAsStringSync());
      if (decoded is Map<String, dynamic>) {
        _items = asList(decoded['items'], SavedDownload.fromJson).toList();
      }
    } on FileSystemException {
      // 没有 / 读不了：空账本。
    } on FormatException {
      // 写坏了：空账本，下次写盘覆盖掉。
    }
  }

  /// 临时文件 + rename（AppConfig.save 同款）：同一目录下 rename 是原子的，
  /// 不会留下半截 JSON。
  Future<void> _persist() async {
    final file = await _locate();
    file.parent.createSync(recursive: true);
    final tmp = File('${file.path}.tmp');
    tmp.writeAsStringSync(
      jsonEncode({
        'items': [for (final item in _items!) item.toJson()],
      }),
      flush: true,
    );
    renameOverSync(tmp, file);
  }

  Future<T> _serial<T>(Future<T> Function() op) {
    final result = _tail.then((_) => op());
    // 失败不往链上带：一次写盘失败不该让后面每次操作都报同一个错。
    _tail = result.then((_) {}, onError: (Object _, StackTrace __) {});
    return result;
  }
}
