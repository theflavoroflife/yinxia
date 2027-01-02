// iOS 原生 iCloud Drive（方案 A2：Security-Scoped Bookmark + 按需缓存）。
// 通过 MethodChannel('yinxia/icloud_drive') 调用 ICloudDriveBridge.swift：
// - 不依赖付费开发者账号的 iCloud Container entitlement；
// - 列目录时自动还原 `.xxx.icloud` 占位文件名；
// - 点播/读取时按需触发系统下载并暂存到 Caches 目录，供 MediaProxy 做完整 Range 读取；
// - 支持直接写入新文件（下载音频/歌词），由 iOS 自动后台同步到用户的 iCloud 2T；
// - 不执行任何远程删除操作。
library;

import 'dart:io';

import 'package:flutter/services.dart';
import 'package:yinxia/l10n/yx_l10n.dart';

import '../../platform/yx_platform.dart';
import 'storage_provider.dart';

const _channel = MethodChannel('yinxia/icloud_drive');

class ICloudDriveProvider extends StorageProvider {
  ICloudDriveProvider({required this.bookmarkId});

  final String bookmarkId;

  static bool get supported => YxPlatform.isIOS;

  /// 弹出系统「文件」选择器，让用户授权一个 iCloud Drive 文件夹并持久化书签。
  static Future<({String id, String name})?> pickFolder() async {
    if (!supported) {
      throw StorageException(
          StorageErrorCode.unsupported, yxTr('iCloud Drive 仅支持 iPhone / iPad'));
    }
    final raw = await _channel.invokeMapMethod<String, dynamic>('pickFolder');
    if (raw == null) return null;
    final id = (raw['id'] as String? ?? '').trim();
    if (id.isEmpty) return null;
    final name = (raw['name'] as String? ?? '').trim();
    return (id: id, name: name.isEmpty ? 'iCloud Drive' : name);
  }

  /// 移除本地保存的目录书签（不删除用户在 iCloud Drive 中的任何文件）。
  static Future<void> removeBookmark(String bookmarkId) async {
    if (!supported || bookmarkId.isEmpty) return;
    try {
      await _channel.invokeMethod<bool>(
        'removeBookmark',
        {'accountId': bookmarkId},
      );
    } on Object {
      // 忽略清理失败。
    }
  }

  @override
  String get kind => 'icloud';

  @override
  StorageCaps get caps => const StorageCaps(
        canWrite: true,
        rangeRead: true,
        maxConcurrent: 2,
        requestsPerSec: 20,
      );

  StorageException _mapError(PlatformException e) {
    final code = switch (e.code) {
      'not_found' => StorageErrorCode.notFound,
      'timeout' => StorageErrorCode.offline,
      _ => StorageErrorCode.protocol,
    };
    return StorageException(code, e.message ?? e.code);
  }

  @override
  Future<void> ensureAuthorized() async {
    if (!supported) {
      throw StorageException(
          StorageErrorCode.unsupported, yxTr('iCloud Drive 仅支持 iPhone / iPad'));
    }
    await list('');
  }

  @override
  Future<List<RemoteEntry>> list(String dir, {String? dirLocator}) async {
    try {
      final raw = await _channel.invokeListMethod<dynamic>('list', {
        'accountId': bookmarkId,
        'dir': dirLocator ?? dir,
      });
      if (raw == null) return const [];
      return [
        for (final item in raw)
          if (item is Map) _entryFromMap(item),
      ];
    } on PlatformException catch (e) {
      throw _mapError(e);
    }
  }

  @override
  Future<RemoteEntry?> stat(String path) async {
    try {
      final raw = await _channel.invokeMapMethod<String, dynamic>('stat', {
        'accountId': bookmarkId,
        'path': path,
      });
      if (raw == null) return null;
      return _entryFromMap(raw);
    } on PlatformException catch (e) {
      throw _mapError(e);
    }
  }

  RemoteEntry _entryFromMap(Map<dynamic, dynamic> m) {
    final path = (m['path'] as String? ?? '').trim();
    final name = (m['name'] as String? ?? '').trim();
    final size = (m['size'] as num?)?.toInt() ?? 0;
    final mtimeSec = (m['mtimeSec'] as num?)?.toInt() ?? 0;
    final isDir = m['isDir'] == true;
    return RemoteEntry(
      path,
      size: size,
      mtimeSec: mtimeSec,
      isDir: isDir,
      label: name.isEmpty ? null : name,
      locator: path,
    );
  }

  @override
  Future<RemoteBody> openRead(
    RemoteEntry file, {
    int? start,
    int? endInclusive,
  }) async {
    final String localPath;
    try {
      final path = await _channel.invokeMethod<String>('ensureLocal', {
        'accountId': bookmarkId,
        'path': file.locator ?? file.path,
      });
      if (path == null || path.isEmpty) {
        throw StorageException(
            StorageErrorCode.notFound, yxTr('未能拉取 iCloud 文件'));
      }
      localPath = path;
    } on PlatformException catch (e) {
      throw _mapError(e);
    }

    final localFile = File(localPath);
    final total = await localFile.length();
    final from = (start ?? 0).clamp(0, total);
    final toExclusive =
        endInclusive == null ? total : (endInclusive + 1).clamp(from, total);
    return RemoteBody(
      localFile.openRead(from, toExclusive),
      totalLength: total,
      contentLength: toExclusive - from,
    );
  }

  @override
  Future<void> writeFile(String path, Uint8List data) async {
    try {
      await _channel.invokeMethod<bool>('writeFile', {
        'accountId': bookmarkId,
        'path': path,
        'data': data,
      });
    } on PlatformException catch (e) {
      throw _mapError(e);
    }
  }

  @override
  Future<void> delete(String path) => throw StorageException(
      StorageErrorCode.unsupported, yxTr('出于安全考虑，音匣不会删除 iCloud Drive 中的原文件'));

  @override
  Future<void> mkdirs(String dir) async {
    try {
      await _channel.invokeMethod<bool>('mkdirs', {
        'accountId': bookmarkId,
        'dir': dir,
      });
    } on PlatformException catch (e) {
      throw _mapError(e);
    }
  }
}
