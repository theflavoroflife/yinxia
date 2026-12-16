// 投递箱在 StorageProvider 上读写文件的几个小动作（design.md §19.10.1）。引擎和
// 向导共用：列目录（没有当空）、整份读、先建目录再写。二进制 ↔ base64 的转换
// 在这里做（过 FFI 的约定，mailbox_repository.dart 文件头）。
import 'dart:convert';
import 'dart:typed_data';

import 'package:yinxia/l10n/yx_l10n.dart';

import '../sources/storage_provider.dart';

/// 列一个目录。目录还不存在当空的；别的错误照抛。
Future<List<RemoteEntry>> listMailboxDir(
    StorageProvider provider, String dir) async {
  try {
    return await provider.list(dir);
  } on StorageException catch (e) {
    if (e.code == StorageErrorCode.notFound) return const [];
    rethrow;
  }
}

/// 整份读下来。超过 [maxBytes] 当协议错误——分段 / 快照 / 元信息都远到不了。
Future<Uint8List> readRemoteFile(StorageProvider provider, RemoteEntry file,
    {int maxBytes = 64 * 1024 * 1024}) async {
  final body = await provider.openRead(file);
  final bytes = BytesBuilder(copy: false);
  await for (final chunk in body.stream) {
    bytes.add(chunk);
    if (bytes.length > maxBytes) {
      throw StorageException(StorageErrorCode.protocol, yxTr('同步文件过大'));
    }
  }
  return bytes.takeBytes();
}

/// 文件不存在时为 null。
Future<Uint8List?> readRemoteFileIfExists(
    StorageProvider provider, String path) async {
  final entry = await provider.stat(path);
  if (entry == null) return null;
  return readRemoteFile(provider, entry);
}

/// 把一份 .yxs（base64）写到 `<dir>/<name>`。[madeDirs] 记着哪些目录已经建过，
/// 同一个目录只 mkdirs 一次（WebDAV 上每层目录一个 MKCOL）。
Future<void> writeRemoteFile(
  StorageProvider provider, {
  required String dir,
  required String name,
  required String base64Data,
  Set<String>? madeDirs,
  String dirKey = '',
}) async {
  if (madeDirs == null || madeDirs.add('$dirKey\n$dir')) {
    await provider.mkdirs(dir);
  }
  await provider.writeFile('$dir/$name', base64Decode(base64Data));
}

/// 把明文（library.json）写进去。
Future<void> writeRemoteText(StorageProvider provider,
    {required String dir, required String name, required String text}) async {
  await provider.mkdirs(dir);
  await provider.writeFile('$dir/$name', Uint8List.fromList(utf8.encode(text)));
}
