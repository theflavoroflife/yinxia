// design.md §7.1：保存远程曲目的原文件，复用播放所用的存储鉴权。
import 'dart:io';

import '../../core/models/library.dart';
import '../../core/models/track.dart';
import '../sources/media_proxy.dart' show RemoteMedia;
import '../sources/storage_provider.dart';

class LibraryTrackDownload {
  LibraryTrackDownload({
    required this.directory,
    required this.cachedFile,
    required this.remoteFile,
    required this.wifiOnlyBlocked,
  });

  final Future<String?> Function() directory;
  final Future<File?> Function(Track track) cachedFile;
  final Future<RemoteMedia?> Function(Track track, LibraryRoot root) remoteFile;
  final Future<bool> Function() wifiOnlyBlocked;
  final _inFlight = <String, Future<File>>{};

  Future<File> save(Track track, LibraryRoot root) => _inFlight.putIfAbsent(
      track.id,
      () => _save(track, root).whenComplete(() {
            _inFlight.remove(track.id);
          }));

  Future<File> _save(Track track, LibraryRoot root) async {
    final path = await directory();
    if (path == null || path.isEmpty) throw StateError('下载目录不可用');
    final destination = await Directory(path).create(recursive: true);
    final staging = await destination.createTemp('.yinxia-');
    final temp = File('${staging.path}${Platform.pathSeparator}audio.part');
    try {
      final cached = await cachedFile(track);
      if (cached != null) {
        await cached.copy(temp.path);
      } else {
        if (await wifiOnlyBlocked()) {
          throw const StorageException(
              StorageErrorCode.offline, '当前为移动网络，已设置仅 Wi-Fi 下载');
        }
        if (!root.isRemote || !root.enabled || root.state != 'ready') {
          throw const StorageException(StorageErrorCode.offline, '曲目来源当前不可用');
        }
        final remote = await remoteFile(track, root);
        if (remote == null) {
          throw const StorageException(StorageErrorCode.notFound, '远程文件不存在');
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
          throw const StorageException(StorageErrorCode.protocol, '下载文件长度不符');
        }
      }
      return _publish(temp, destination, track.path.split('/').last);
    } finally {
      await staging.delete(recursive: true);
    }
  }

  File _publish(File temp, Directory directory, String originalName) {
    var name = originalName
        .replaceAll(RegExp(r'[<>:"/\\|?*\x00-\x1f]'), '_')
        .replaceFirst(RegExp(r'[. ]+$'), '');
    if (name.isEmpty) name = '音频';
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
          File('${directory.path}${Platform.pathSeparator}$candidate');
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
