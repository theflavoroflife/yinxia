// design.md §19.8.3：远程音频写入本机缓存，核心只管理 SQLite 索引与 LRU。
import 'dart:async';
import 'dart:collection';
import 'dart:io';

import 'package:yinxia/l10n/yx_l10n.dart';

import '../../core/core_client.dart';
import '../../core/ffi/core_methods.dart';
import '../../core/models/track.dart';
import '../../platform/yx_platform.dart';
import '../library/data/library_repository.dart';
import 'account_repository.dart';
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
  })  : _core = core,
        _library = library,
        _resolveProvider = resolveProvider ?? accounts.providerFor,
        _directory = Directory(parentDirectory.isEmpty
            ? legacyDirectory(dataDir)
            : customDirectory(parentDirectory));

  final CoreClient _core;
  final LibraryRepository _library;
  final Future<StorageProvider> Function(String accountId) _resolveProvider;
  final Directory _directory;
  int maxBytes;
  bool wifiOnly;
  final Future<bool> Function() isMetered;
  final _inFlight = <String, Future<bool>>{};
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
      if (YxPlatform.isAndroid && wifiOnly && await isMetered()) {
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
      final remote = track.size > 0
          ? RemoteEntry(remotePath,
              size: track.size,
              mtimeSec: track.mtime ~/ 1000,
              locator: track.locator)
          : await provider.stat(remotePath);
      if (remote == null) {
        throw StorageException(StorageErrorCode.notFound, yxTr('远程文件不存在'));
      }

      await _directory.create(recursive: true);
      final name = '${track.id}.${_extension(track)}';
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
      if (await finalFile.exists()) await finalFile.delete();
      await partFile.rename(finalFile.path);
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
      final audioName = name.endsWith('.part')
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

  String _extension(Track track) {
    final raw =
        track.format?.toLowerCase() ?? track.path.split('.').last.toLowerCase();
    final safe = raw.replaceAll(RegExp('[^a-z0-9]'), '');
    return safe.isEmpty ? 'audio' : safe;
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
