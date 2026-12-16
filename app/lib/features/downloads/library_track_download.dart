// design.md §7.1：保存远程曲目的原文件，复用播放所用的存储鉴权。
//
// 存下来的文件记进 SavedDownloadStore（saved_downloads.dart）：下载页据此
// 列出、导出、删除（§7.2）；账上有这笔且文件还在时不再传输。
import 'dart:io';

import 'package:flutter/foundation.dart' show debugPrint;
import 'package:yinxia/l10n/yx_l10n.dart';

import '../../core/models/library.dart';
import '../../core/models/track.dart';
import '../../platform/yx_platform.dart';
import '../sources/media_proxy.dart' show RemoteMedia;
import '../sources/storage_provider.dart';
import 'saved_downloads.dart';

class LibraryTrackDownload {
  LibraryTrackDownload({
    required this.directory,
    required this.cachedFile,
    required this.remoteFile,
    required this.wifiOnlyBlocked,
    required this.store,
  });

  final Future<String?> Function() directory;
  final Future<File?> Function(Track track) cachedFile;
  final Future<RemoteMedia?> Function(Track track, LibraryRoot root) remoteFile;
  final Future<bool> Function() wifiOnlyBlocked;

  /// 唱盘页下载的账本（saved_downloads.dart 文件头）。
  final SavedDownloadStore store;
  final _inFlight = <String, Future<File>>{};

  Future<File> save(Track track, LibraryRoot root) => _inFlight.putIfAbsent(
      track.id,
      () => _save(track, root).whenComplete(() {
            _inFlight.remove(track.id);
          }));

  Future<File> _save(Track track, LibraryRoot root) async {
    // 账上有这笔、文件还在：不重复传输——唱盘页再点一次「下载」不该多出
    // 一个 "(2)" 副本。账本读不了就当没有这笔，下载照常。
    SavedDownload? saved;
    try {
      saved = await store.find(track.id);
    } on Object {
      // 见上。
    }
    if (saved != null && File(saved.path).existsSync()) {
      return File(saved.path);
    }
    final path = await directory();
    if (path == null || path.isEmpty) throw StateError(yxTr('下载目录不可用'));
    final destination = await Directory(path).create(recursive: true);
    final staging = await destination.createTemp('.yinxia-');
    final temp = File('${staging.path}${YxPlatform.pathSeparator}audio.part');
    try {
      final cached = await cachedFile(track);
      if (cached != null) {
        await cached.copy(temp.path);
      } else {
        if (await wifiOnlyBlocked()) {
          throw StorageException(
              StorageErrorCode.offline, yxTr('当前为移动网络，已设置仅 Wi-Fi 下载'));
        }
        if (!root.isRemote || !root.enabled || root.state != 'ready') {
          throw StorageException(StorageErrorCode.offline, yxTr('曲目来源当前不可用'));
        }
        final remote = await remoteFile(track, root);
        if (remote == null) {
          throw StorageException(StorageErrorCode.notFound, yxTr('远程文件不存在'));
        }
        await remote.provider.ensureAuthorized();
        final body = await remote.provider.openRead(remote.file);
        final sink = temp.openWrite();
        try {
          await sink.addStream(body.stream);
        } finally {
          await sink.close();
        }
        final expected =
            body.totalLength ?? body.contentLength ?? remote.file.size;
        if (expected > 0 && await temp.length() != expected) {
          throw StorageException(StorageErrorCode.protocol, yxTr('下载文件长度不符'));
        }
      }
      final file = _publish(temp, destination, track.path.split('/').last);
      await _record(file, track, root);
      return file;
    } finally {
      await staging.delete(recursive: true);
    }
  }

  /// 账写不进去不算下载失败：文件已经在盘上了。提示失败、再点一次落个
  /// "(2)" 副本，比下载页少列一行糟得多。
  Future<void> _record(File file, Track track, LibraryRoot root) async {
    try {
      await store.put(SavedDownload(
        trackId: track.id,
        rootId: root.id,
        title: track.title,
        artist: track.artist,
        album: track.album,
        path: file.path,
        bytes: await file.length(),
        savedAt: DateTime.now().millisecondsSinceEpoch,
      ));
    } on Object catch (e) {
      debugPrint('唱盘页下载：账本没写进去：$e');
    }
  }

  File _publish(File temp, Directory directory, String originalName) {
    var name = originalName
        .replaceAll(RegExp(r'[<>:"/\\|?*\x00-\x1f]'), '_')
        .replaceFirst(RegExp(r'[. ]+$'), '');
    if (name.isEmpty) name = yxTr('音频');
    if (RegExp(r'^(CON|PRN|AUX|NUL|COM[1-9]|LPT[1-9])(?:\.|$)',
            caseSensitive: false)
        .hasMatch(name)) {
      name = '_$name';
    }
    final dot = name.lastIndexOf('.');
    final stem = dot > 0 ? name.substring(0, dot) : name;
    final extension = dot > 0 ? name.substring(dot) : '';
    for (var index = 1;; index++) {
      final candidate = index == 1 ? name : '$stem ($index)$extension';
      final target =
          File('${directory.path}${YxPlatform.pathSeparator}$candidate');
      if (FileSystemEntity.typeSync(target.path, followLinks: false) !=
          FileSystemEntityType.notFound) {
        continue;
      }
      try {
        target.createSync(exclusive: true);
      } on FileSystemException {
        if (FileSystemEntity.typeSync(target.path, followLinks: false) !=
            FileSystemEntityType.notFound) {
          continue;
        }
        rethrow;
      }
      try {
        return temp.renameSync(target.path);
      } on Object {
        target.deleteSync();
        rethrow;
      }
    }
  }
}
