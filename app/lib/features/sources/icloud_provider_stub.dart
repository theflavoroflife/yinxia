// 网页端占位：iCloud Drive 书签授权仅在 iOS 上可用。
import 'dart:typed_data';

import 'storage_provider.dart';

class ICloudDriveProvider extends StorageProvider {
  ICloudDriveProvider({required this.bookmarkId});

  final String bookmarkId;

  static bool get supported => false;

  static Future<({String id, String name})?> pickFolder() async => null;

  static Future<void> removeBookmark(String bookmarkId) async {}

  @override
  String get kind => 'icloud';

  @override
  StorageCaps get caps => const StorageCaps(
        canWrite: false,
        rangeRead: false,
        maxConcurrent: 1,
        requestsPerSec: 10,
      );

  @override
  Future<void> ensureAuthorized() => throw const StorageException(
      StorageErrorCode.unsupported, 'iCloud Drive 仅支持 iPhone / iPad');

  @override
  Future<List<RemoteEntry>> list(String dir, {String? dirLocator}) =>
      ensureAuthorized().then((_) => const []);

  @override
  Future<RemoteEntry?> stat(String path) =>
      ensureAuthorized().then((_) => null);

  @override
  Future<RemoteBody> openRead(RemoteEntry file,
          {int? start, int? endInclusive}) =>
      ensureAuthorized().then((_) => throw StateError('unreachable'));

  @override
  Future<void> writeFile(String path, Uint8List data) => ensureAuthorized();

  @override
  Future<void> delete(String path) => ensureAuthorized();

  @override
  Future<void> mkdirs(String dir) => ensureAuthorized();
}
