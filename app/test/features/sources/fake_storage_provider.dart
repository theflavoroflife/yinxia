// 内存里的 StorageProvider：投递箱引擎的用例让两三个真核心共用同一个「网盘」。
// 目录树用两个集合表示（目录名、文件名 → 字节），路径和真 provider 一样是相对
// 账号根的正斜杠路径。[offline] 一拨，所有操作都报 offline；[failWrites] 让写
// 和删失败（模拟网盘中途断掉）。[clockSec] 决定新文件的 mtime，整理逻辑要靠
// 它判断「放了 30 天没有」。
import 'dart:typed_data';

import 'package:yinxia/features/sources/storage_provider.dart';

class FakeStorageProvider extends StorageProvider {
  @override
  String get kind => 'fake';

  @override
  StorageCaps get caps => const StorageCaps(
      canWrite: true, rangeRead: true, maxConcurrent: 4, requestsPerSec: 8);

  bool offline = false;
  bool failWrites = false;

  final files = <String, Uint8List>{};
  final dirs = <String>{};
  final mtimes = <String, int>{};

  int clockSec = 1700000000;

  /// 每次写 / 删 / 建目录记一笔（断言「这一轮只写了 device.yxs」用）。
  final writes = <String>[];

  /// 哪些路径被读过了。
  final reads = <String>[];

  void _check() {
    if (offline) {
      throw const StorageException(StorageErrorCode.offline, '网盘离线');
    }
  }

  void _checkWrite() {
    _check();
    if (failWrites) {
      throw const StorageException(StorageErrorCode.offline, '写到一半断了');
    }
  }

  @override
  Future<void> ensureAuthorized() async => _check();

  @override
  Future<List<RemoteEntry>> list(String dir, {String? dirLocator}) async {
    _check();
    // 和真网盘一样：目录没建过、下面也没有文件，就是不存在。
    if (dir.isNotEmpty &&
        !dirs.contains(dir) &&
        !files.keys.any((p) => p.startsWith('$dir/'))) {
      throw StorageException(StorageErrorCode.notFound, '目录不存在：$dir');
    }
    final prefix = dir.isEmpty ? '' : '$dir/';
    String? child(String path) {
      if (!path.startsWith(prefix)) return null;
      final rest = path.substring(prefix.length);
      return rest.isEmpty || rest.contains('/') ? null : rest;
    }

    final entries = <String, RemoteEntry>{};
    for (final d in dirs) {
      final name = child(d);
      if (name != null) {
        entries[name] = RemoteEntry(d, size: 0, mtimeSec: 0, isDir: true);
      }
    }
    for (final e in files.entries) {
      final name = child(e.key);
      if (name != null) {
        entries[name] = RemoteEntry(e.key,
            size: e.value.length, mtimeSec: mtimes[e.key] ?? 0);
      }
    }
    return entries.values.toList();
  }

  @override
  Future<RemoteEntry?> stat(String path) async {
    _check();
    final bytes = files[path];
    if (bytes != null) {
      return RemoteEntry(path, size: bytes.length, mtimeSec: mtimes[path] ?? 0);
    }
    if (dirs.contains(path)) {
      return RemoteEntry(path, size: 0, mtimeSec: 0, isDir: true);
    }
    return null;
  }

  @override
  Future<RemoteBody> openRead(RemoteEntry file,
      {int? start, int? endInclusive}) async {
    _check();
    reads.add(file.path);
    var bytes = files[file.path];
    if (bytes == null) {
      throw StorageException(StorageErrorCode.notFound, '文件不存在：${file.path}');
    }
    if (start != null || endInclusive != null) {
      final from = start ?? 0;
      final to = (endInclusive ?? bytes.length - 1) + 1;
      bytes = Uint8List.sublistView(bytes, from, to);
    }
    return RemoteBody(Stream.value(Uint8List.fromList(bytes)),
        totalLength: bytes.length, contentLength: bytes.length);
  }

  @override
  Future<void> writeFile(String path, Uint8List data) async {
    _checkWrite();
    files[path] = Uint8List.fromList(data);
    mtimes[path] = clockSec;
    writes.add(path);
  }

  /// 模拟只肯删空目录的服务器（个别 WebDAV 实现是这样）：真 WebDAV / Drive /
  /// 百度给一个目录都是整棵删掉，缺省也按这个来。
  bool refuseNonEmptyDelete = false;

  @override
  Future<void> delete(String path) async {
    _checkWrite();
    final prefix = '$path/';
    final hasChildren = files.keys.any((p) => p.startsWith(prefix)) ||
        dirs.any((d) => d.startsWith(prefix));
    if (hasChildren && refuseNonEmptyDelete) return;
    files.removeWhere((p, _) => p.startsWith(prefix));
    dirs.removeWhere((d) => d == path || d.startsWith(prefix));
    files.remove(path);
    writes.add('-$path');
  }

  @override
  Future<void> mkdirs(String dir) async {
    _checkWrite();
    var prefix = '';
    for (final part in dir.split('/')) {
      prefix = prefix.isEmpty ? part : '$prefix/$part';
      dirs.add(prefix);
    }
  }

  /// 这个目录下（不含子目录）的文件名。
  List<String> names(String dir) => [
        for (final path in files.keys)
          if (path.startsWith('$dir/') &&
              !path.substring(dir.length + 1).contains('/'))
            path.substring(dir.length + 1),
      ];

  /// 把时钟往前拨。
  void advance(Duration d) => clockSec += d.inSeconds;
}
