// design.md §19.8.3：远程音频写入本机缓存，核心只管理 SQLite 索引与 LRU。
import 'dart:async';
import 'dart:collection';
import 'dart:io';

import 'package:yinxia/l10n/yx_l10n.dart';

import '../../core/atomic_file.dart';
import '../../core/core_client.dart';
import '../../core/ffi/core_methods.dart';
import '../../core/models/library.dart';
import '../../core/models/track.dart';
import '../../platform/yx_platform.dart';
import '../library/data/library_repository.dart';
import 'account_repository.dart';
import 'media_proxy.dart' show MediaStreamTee;
import 'storage_provider.dart';

class CacheStats {
  const CacheStats({required this.bytes, required this.count});
  final int bytes;
  final int count;
}

class OfflineCache {
  OfflineCache({
    required CoreClient core,
    required LibraryRepository library,
    required AccountRepository accounts,
    required String dataDir,
    String parentDirectory = '',
    required this.maxBytes,
    required this.wifiOnly,
    required this.isMetered,
    Future<StorageProvider> Function(String accountId)? resolveProvider,
    this.resolveDownloadRemote,
  })  : _core = core,
        _library = library,
        _resolveProvider = resolveProvider ?? accounts.providerFor,
        _directory = Directory(parentDirectory.isEmpty
            ? legacyDirectory(dataDir)
            : customDirectory(parentDirectory));

  final CoreClient _core;
  final LibraryRepository _library;
  final Future<StorageProvider> Function(String accountId) _resolveProvider;

  /// 可选钩子：下载缓存时按当前音质策略优先解析云端省流副本（返回 null 则下载原文件）。
  final Future<RemoteEntry?> Function(
          Track track, LibraryRoot root, StorageProvider provider)?
      resolveDownloadRemote;
  final Directory _directory;
  int maxBytes;
  bool wifiOnly;
  final Future<bool> Function() isMetered;
  final _inFlight = <String, Future<bool>>{};
  final _streamTees = <String>{};
  final _waiters = Queue<Completer<void>>();
  int _active = 0;

  static String legacyDirectory(String dataDir) =>
      '${Directory(dataDir).absolute.path}${YxPlatform.pathSeparator}cache'
      '${YxPlatform.pathSeparator}audio';

  /// 只在独立子目录里管理缓存文件，避免清理用户所选文件夹中的其他文件。
  static String customDirectory(String parent) =>
      Directory(parent).absolute.uri.resolve('YinxiaCache/audio').toFilePath();

  String get directoryPath => _directory.path;

  Future<File?> cachedFile(Track track) async {
    final data = await _core.call(CoreMethods.cacheList, {'trackId': track.id});
    for (final row in data['items'] as List? ?? const []) {
      if (row is! Map<String, dynamic> || row['trackId'] != track.id) continue;
      if (row['srcMtime'] != track.mtime) {
        await _removeRow(track.id, row['file'] as String? ?? '');
        return null;
      }
      final fileName = row['file'] as String? ?? '';
      final file = _fileFor(fileName);
      if (file == null || !await file.exists()) {
        if (!await _directory.exists()) return null;
        await _removeRow(track.id, fileName);
        return null;
      }
      await _core.call(CoreMethods.cacheTouch, {'trackId': track.id});
      return file;
    }
    return null;
  }

  /// 开启一条「边播边写缓存」分流：由 [MediaProxy] 在同一条上游 HTTP 流上直接
  /// 写入临时文件，流读完后原子更名并登记 SQLite 缓存索引，不产生第二条重复下载流量。
  Future<MediaStreamTee?> openStreamTee(
    Track track, {
    String? extOverride,
    void Function()? onCommitted,
  }) async {
    if (maxBytes <= 0) return null;
    if (_inFlight.containsKey(track.id) || _streamTees.contains(track.id)) {
      return null;
    }
    // 边播边写缓存复用的是当前播放已经下载下来的同一条流，不产生任何额外流量，
    // 所以即便处于移动网络 + 「仅 Wi-Fi 下载」也照常落盘，确保重听同一首时 0 流量。
    final existing = await cachedFile(track);
    if (existing != null) return null;

    await _directory.create(recursive: true);
    final ext = _safeExtension(extOverride) ?? _extension(track);
    final name = '${track.id}.$ext';
    final finalFile =
        File('${_directory.path}${YxPlatform.pathSeparator}$name');
    final partFile = File('${finalFile.path}.stream.part');
    if (await partFile.exists()) {
      try {
        await partFile.delete();
      } on Object {
        return null;
      }
    }

    _streamTees.add(track.id);
    final sink = partFile.openWrite();
    var written = 0;
    var failed = false;
    var finalized = false;

    Future<void> cleanupPart() async {
      try {
        await sink.close();
      } on Object {
        // 忽略关闭错误。
      }
      await _deletePath(partFile.path);
      _streamTees.remove(track.id);
    }

    return MediaStreamTee(
      onChunk: (chunk) {
        if (failed || finalized) return;
        try {
          sink.add(chunk);
          written += chunk.length;
        } on Object {
          failed = true;
        }
      },
      commit: (expectedSize) async {
        if (finalized) return;
        finalized = true;
        try {
          await sink.flush();
          await sink.close();
          if (failed ||
              written <= 0 ||
              (expectedSize > 0 && written != expectedSize)) {
            await _deletePath(partFile.path);
            return;
          }
          await renameOver(partFile, finalFile);
          final result = await _core.call(CoreMethods.cachePut, {
            'trackId': track.id,
            'file': name,
            'size': written,
            'srcMtime': track.mtime,
            'maxBytes': maxBytes,
            'pinned': false,
          });
          await _deleteRows(result['evicted']);
          if (result['stored'] != true) {
            await _deletePath(finalFile.path);
            return;
          }
          onCommitted?.call();
        } on Object {
          await _deletePath(partFile.path);
        } finally {
          _streamTees.remove(track.id);
        }
      },
      abort: () async {
        if (finalized) return;
        finalized = true;
        await cleanupPart();
      },
    );
  }

  /// 将本地刚下载好的音频文件直接转入离线缓存并登记 SQLite 索引（LRU 管理），
  /// 避免上传到 Google Drive 后再次从云端拉取消耗二次流量（docs/mobile-downloader-design.md §4.4）。
  Future<bool> adoptFile(
    Track track,
    File localFile, {
    String? extOverride,
    bool deleteSource = true,
    bool pinned = false,
  }) async {
    if (maxBytes <= 0 || !await localFile.exists()) return false;
    await _directory.create(recursive: true);
    final ext = _safeExtension(extOverride) ?? _extension(track);
    final name = '${track.id}.$ext';
    final finalFile =
        File('${_directory.path}${YxPlatform.pathSeparator}$name');
    final partFile = File('${finalFile.path}.adopt.part');
    try {
      if (await partFile.exists()) await partFile.delete();
      // 同盘优先直接 rename 零拷贝；跨盘时退回流式复制再按需删源文件。
      var moved = false;
      if (deleteSource) {
        try {
          await localFile.rename(partFile.path);
          moved = true;
        } on FileSystemException {
          moved = false;
        }
      }
      if (!moved) {
        await localFile.copy(partFile.path);
      }
      final size = await partFile.length();
      if (size <= 0) {
        await _deletePath(partFile.path);
        return false;
      }
      await renameOver(partFile, finalFile);
      final result = await _core.call(CoreMethods.cachePut, {
        'trackId': track.id,
        'file': name,
        'size': size,
        'srcMtime': track.mtime,
        'maxBytes': maxBytes,
        'pinned': pinned,
      });
      await _deleteRows(result['evicted']);
      if (result['stored'] != true) {
        await _deletePath(finalFile.path);
        return false;
      }
      if (deleteSource && !moved) {
        await _deletePath(localFile.path);
      }
      return true;
    } on Object {
      await _deletePath(partFile.path);
      return false;
    }
  }

  Future<bool> download(String trackId, {bool pinned = false}) {
    final current = _inFlight[trackId];
    if (current != null) return current;
    final future = _download(trackId, pinned: pinned);
    _inFlight[trackId] = future;
    return future.whenComplete(() => _inFlight.remove(trackId));
  }

  Future<bool> _download(String trackId, {required bool pinned}) async {
    await _acquire();
    String? partPath;
    String? finalPath;
    try {
      final track = await _library.getTrack(trackId);
      final cached = await cachedFile(track);
      if (cached != null) {
        if (pinned) await pin([trackId], true);
        return true;
      }
      if ((YxPlatform.isAndroid || YxPlatform.isIOS) &&
          wifiOnly &&
          await isMetered()) {
        throw StorageException(
            StorageErrorCode.offline, yxTr('当前为移动网络，已按“仅 Wi-Fi 下载”跳过'));
      }
      final roots = await _library.roots();
      final root = roots.where((item) => item.id == track.rootId).firstOrNull;
      if (root == null ||
          !root.isRemote ||
          root.accountId == null ||
          !root.enabled ||
          root.state != 'ready') {
        throw StorageException(StorageErrorCode.offline, yxTr('曲目来源当前不可用'));
      }
      final provider = await _resolveProvider(root.accountId!);
      await provider.ensureAuthorized();
      final base = root.locator ?? '';
      final remotePath = base.isEmpty ? track.path : '$base/${track.path}';
      RemoteEntry? variant;
      if (resolveDownloadRemote != null) {
        try {
          variant = await resolveDownloadRemote!(track, root, provider);
        } on Object {
          variant = null;
        }
      }
      final remote = variant ??
          (track.size > 0
              ? RemoteEntry(remotePath,
                  size: track.size,
                  mtimeSec: track.mtime ~/ 1000,
                  locator: track.locator)
              : await provider.stat(remotePath));
      if (remote == null) {
        throw StorageException(StorageErrorCode.notFound, yxTr('远程文件不存在'));
      }

      await _directory.create(recursive: true);
      final ext = (variant != null
              ? _safeExtension(variant.name.split('.').last)
              : null) ??
          _extension(track);
      final name = '${track.id}.$ext';
      final finalFile =
          File('${_directory.path}${YxPlatform.pathSeparator}$name');
      final partFile = File('${finalFile.path}.part');
      finalPath = finalFile.path;
      partPath = partFile.path;
      if (await partFile.exists()) await partFile.delete();
      final body = await provider.openRead(remote);
      final sink = partFile.openWrite();
      var size = 0;
      try {
        await for (final chunk in body.stream) {
          sink.add(chunk);
          size += chunk.length;
        }
        await sink.flush();
        await sink.close();
      } on Object {
        await sink.close();
        rethrow;
      }
      final expected = body.totalLength ?? body.contentLength ?? remote.size;
      if (expected > 0 && size != expected) {
        throw StorageException(StorageErrorCode.protocol, yxTr('缓存文件长度不符'));
      }
      await renameOver(partFile, finalFile);
      final result = await _core.call(CoreMethods.cachePut, {
        'trackId': track.id,
        'file': name,
        'size': size,
        'srcMtime': track.mtime,
        'maxBytes': maxBytes,
        'pinned': pinned,
      });
      await _deleteRows(result['evicted']);
      if (result['stored'] != true) {
        await _deletePath(finalFile.path);
        return false;
      }
      return true;
    } on Object {
      if (partPath != null) await _deletePath(partPath);
      if (finalPath != null) await _deletePath(finalPath);
      rethrow;
    } finally {
      _release();
    }
  }

  Future<void> reconcile() async {
    await _directory.create(recursive: true);
    await trim();
    final rows = await list();
    final indexed = <String>{};
    for (final row in rows) {
      final id = row['trackId'] as String? ?? '';
      final name = row['file'] as String? ?? '';
      final file = _fileFor(name);
      if (file == null || !await file.exists()) {
        await _core.call(CoreMethods.cacheRemove, {'trackId': id});
      } else {
        indexed.add(name);
      }
    }
    await for (final entity in _directory.list(followLinks: false)) {
      final name = entity.uri.pathSegments.last;
      final audioName = name.endsWith('.stream.part')
          ? name.substring(0, name.length - '.stream.part'.length)
          : name.endsWith('.part')
              ? name.substring(0, name.length - '.part'.length)
              : name;
      if (entity is File &&
          _cacheName.hasMatch(audioName) &&
          !indexed.contains(name)) {
        await entity.delete();
      }
    }
  }

  Future<void> trim() async {
    final trimmed =
        await _core.call(CoreMethods.cacheTrim, {'maxBytes': maxBytes});
    await _deleteRows(trimmed['files']);
  }

  Future<List<Map<String, dynamic>>> list() async {
    final data = await _core.call(CoreMethods.cacheList);
    return (data['items'] as List? ?? const [])
        .whereType<Map<String, dynamic>>()
        .toList();
  }

  Future<CacheStats> stats() async {
    final data = await _core.call(CoreMethods.cacheStats);
    return CacheStats(
        bytes: data['bytes'] as int? ?? 0, count: data['count'] as int? ?? 0);
  }

  Future<void> remove(String trackId) async {
    final data =
        await _core.call(CoreMethods.cacheRemove, {'trackId': trackId});
    await _deleteRows([
      {'file': data['file']}
    ]);
  }

  Future<void> pin(List<String> trackIds, bool pinned) async {
    if (trackIds.isEmpty) return;
    await _core
        .call(CoreMethods.cachePin, {'trackIds': trackIds, 'pinned': pinned});
  }

  Future<void> clearUnpinned() async {
    final data = await _core.call(CoreMethods.cacheClearUnpinned);
    await _deleteRows(data['files']);
  }

  File? _fileFor(String name) {
    if (!_cacheName.hasMatch(name)) return null;
    return File('${_directory.path}${YxPlatform.pathSeparator}$name');
  }

  static final _cacheName =
      RegExp(r'^[a-f0-9]{8}(?:-[a-f0-9]{4}){3}-[a-f0-9]{12}\.[a-z0-9]+$');

  String? _safeExtension(String? raw) {
    if (raw == null) return null;
    final safe = raw.toLowerCase().replaceAll(RegExp('[^a-z0-9]'), '');
    return safe.isEmpty ? null : safe;
  }

  String _extension(Track track) {
    final raw =
        track.format?.toLowerCase() ?? track.path.split('.').last.toLowerCase();
    return _safeExtension(raw) ?? 'audio';
  }

  Future<void> _deleteRows(dynamic rows) async {
    if (rows is! List) return;
    for (final row in rows) {
      if (row is Map<String, dynamic>) {
        final name = row['file'] as String? ?? '';
        final file = _fileFor(name);
        if (file != null) await _deletePath(file.path);
      }
    }
  }

  Future<void> _removeRow(String trackId, String fileName) async {
    await _core.call(CoreMethods.cacheRemove, {'trackId': trackId});
    final file = _fileFor(fileName);
    if (file != null) await _deletePath(file.path);
  }

  Future<void> _deletePath(String path) async {
    final file = File(path);
    if (await file.exists()) {
      await file.delete();
    }
  }

  Future<void> _acquire() async {
    if (_active < 2) {
      _active++;
      return;
    }
    final waiter = Completer<void>();
    _waiters.add(waiter);
    await waiter.future;
  }

  void _release() {
    if (_waiters.isNotEmpty) {
      _waiters.removeFirst().complete();
    } else {
      _active--;
    }
  }
}
