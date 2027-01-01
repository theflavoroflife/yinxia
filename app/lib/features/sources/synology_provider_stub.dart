// 群晖 QuickConnect 网页端占位实现（网页端不直连 QuickConnect，避免引入 dart:io）。
import 'dart:typed_data';

import 'package:yinxia/l10n/yx_l10n.dart';

import 'storage_provider.dart';

String normalizeQuickConnectId(String raw) => throw StorageException(
      StorageErrorCode.unsupported,
      yxTr('群晖 QuickConnect 音乐源仅支持只读浏览和播放'),
    );

class SynologyProvider extends StorageProvider {
  SynologyProvider({
    required this.qcId,
    required this.username,
    required this.password,
    Object? client,
    Uri? discoveryEndpoint,
    Uri? directBase,
  });

  final String qcId;
  final String username;
  final String password;

  @override
  String get kind => 'synology';

  @override
  StorageCaps get caps => const StorageCaps(
        canWrite: false,
        rangeRead: true,
        maxConcurrent: 2,
        requestsPerSec: 6,
      );

  @override
  StorageException? get writeBlocked => StorageException(
        StorageErrorCode.unsupported,
        yxTr('群晖 QuickConnect 音乐源仅支持只读浏览和播放'),
      );

  @override
  void close() {}

  @override
  Future<void> ensureAuthorized() async => throw writeBlocked!;

  @override
  Future<List<RemoteEntry>> list(String dir, {String? dirLocator}) async =>
      throw writeBlocked!;

  @override
  Future<RemoteEntry?> stat(String path) async => throw writeBlocked!;

  @override
  Future<RemoteBody> openRead(
    RemoteEntry file, {
    int? start,
    int? endInclusive,
  }) async =>
      throw writeBlocked!;

  @override
  Future<void> writeFile(String path, Uint8List data) async =>
      throw writeBlocked!;

  @override
  Future<void> delete(String path) async => throw writeBlocked!;

  @override
  Future<void> mkdirs(String dir) async => throw writeBlocked!;
}
