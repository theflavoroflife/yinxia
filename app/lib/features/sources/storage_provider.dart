// design.md §19.4：远程文件的发现、流式读取与可选写入。
import 'dart:collection';
import 'dart:math' show max, min;
import 'dart:typed_data';

import 'package:yinxia/l10n/yx_l10n.dart';

class RemoteEntry {
  const RemoteEntry(this.path,
      {required this.size,
      required this.mtimeSec,
      this.isDir = false,
      this.label,
      this.locator,
      this.etag});
  final String path;
  final int size;
  final int mtimeSec;
  final bool isDir;
  final String? label;
  final String? locator;
  final String? etag;
  String get name => label ?? path.split('/').last;
}

class StorageCaps {
  const StorageCaps(
      {required this.canWrite,
      required this.rangeRead,
      required this.maxConcurrent,
      required this.requestsPerSec});
  final bool canWrite;
  final bool rangeRead;
  final int maxConcurrent;
  final double requestsPerSec;
}

class RemoteBody {
  const RemoteBody(this.stream,
      {this.totalLength, this.contentLength, this.contentType});
  final Stream<List<int>> stream;
  final int? totalLength;
  final int? contentLength;
  final String? contentType;
}

enum StorageErrorCode {
  authRequired,
  notFound,
  rateLimited,
  offline,
  quota,
  conflict,
  unsupported,
  protocol,
}

class StorageException implements Exception {
  const StorageException(this.code, this.message, {this.retryAfter});
  final StorageErrorCode code;
  final String message;
  final Duration? retryAfter;
  @override
  String toString() => message;
}

abstract class StorageProvider {
  String get kind;
  StorageCaps get caps;

  /// [StorageCaps.canWrite] 为假时抛给调用方的那个异常（说清楚为什么、怎么
  /// 办）；null 表示这个网盘本来就只读，调用方用自己的套话。
  StorageException? get writeBlocked => null;

  Future<void> ensureAuthorized();
  Future<List<RemoteEntry>> list(String dir, {String? dirLocator});
  Future<RemoteEntry?> stat(String path);
  Future<RemoteBody> openRead(RemoteEntry file,
      {int? start, int? endInclusive});
  Future<void> writeFile(String path, Uint8List data);
  Future<void> delete(String path);
  Future<void> mkdirs(String dir);
  void close() {}

  Stream<RemoteEntry> walk(String dir, {String? dirLocator}) async* {
    final queue = Queue<({String path, String? locator})>()
      ..add((path: dir, locator: dirLocator));
    final visited = <String>{dirLocator ?? dir};
    final concurrency = max(1, caps.maxConcurrent);
    while (queue.isNotEmpty) {
      // 按 caps.maxConcurrent 分批并发列子目录，减少多专辑目录的串行 RTT。
      final take = min(queue.length, concurrency);
      final batch = [for (var i = 0; i < take; i++) queue.removeFirst()];
      final listings = await Future.wait([
        for (final folder in batch)
          list(folder.path, dirLocator: folder.locator),
      ]);
      for (final children in listings) {
        for (final child in children) {
          if (child.isDir && visited.add(child.locator ?? child.path)) {
            queue.add((path: child.path, locator: child.locator));
          }
          yield child;
        }
      }
    }
  }

  Future<Uint8List> readRange(RemoteEntry file, int offset, int length) async {
    if (offset < 0 || length < 0 || offset + length > file.size) {
      throw RangeError('读取区间超出文件大小');
    }
    if (length == 0) return Uint8List(0);
    final body =
        await openRead(file, start: offset, endInclusive: offset + length - 1);
    final bytes = BytesBuilder(copy: false);
    await for (final chunk in body.stream) {
      bytes.add(chunk);
      if (bytes.length > length) break;
    }
    if (bytes.length != length) {
      throw StorageException(StorageErrorCode.protocol, yxTr('远程文件的区间长度不符'));
    }
    return bytes.takeBytes();
  }
}
