// 跨端下载器的目标存储位置模型（docs/mobile-downloader-design.md §4.3）。
//
// 纯 Dart，不碰 dart:io，支持 JSON 往返持久化到 AppConfig（按设备独立保存）。
library;

enum DownloadDestinationType { local, googleDrive }

class DownloadDestination {
  const DownloadDestination({
    required this.type,
    this.localDir,
    this.accountId,
    this.driveFolderId,
    this.driveFolderName,
    this.driveDisplayPath,
  });

  /// 默认本地下载目录（具体路径回退 `downloadSettingsProvider.dir`）。
  const DownloadDestination.local([String? dir])
      : type = DownloadDestinationType.local,
        localDir = dir,
        accountId = null,
        driveFolderId = null,
        driveFolderName = null,
        driveDisplayPath = null;

  const DownloadDestination.googleDrive({
    required String this.accountId,
    required String this.driveFolderId,
    required String this.driveFolderName,
    String? displayPath,
  })  : type = DownloadDestinationType.googleDrive,
        localDir = null,
        driveDisplayPath = displayPath;

  final DownloadDestinationType type;
  final String? localDir;
  final String? accountId;
  final String? driveFolderId;
  final String? driveFolderName;
  final String? driveDisplayPath;

  bool get isGoogleDrive =>
      type == DownloadDestinationType.googleDrive &&
      (accountId?.isNotEmpty ?? false) &&
      (driveFolderId?.isNotEmpty ?? false);

  /// 给界面顶部「保存到：…」用的简短路径文案。
  String displayLabel({String fallbackLocalDir = ''}) {
    if (isGoogleDrive) {
      final path = (driveDisplayPath?.trim().isNotEmpty ?? false)
          ? driveDisplayPath!.trim()
          : (driveFolderName?.trim().isNotEmpty ?? false)
              ? driveFolderName!.trim()
              : driveFolderId!;
      return 'Google Drive / $path';
    }
    final dir = (localDir?.trim().isNotEmpty ?? false)
        ? localDir!.trim()
        : fallbackLocalDir;
    return dir.isEmpty ? '本地下载目录' : dir;
  }

  Map<String, dynamic> toJson() => {
        'type': type.name,
        if (localDir != null && localDir!.isNotEmpty) 'localDir': localDir,
        if (accountId != null && accountId!.isNotEmpty) 'accountId': accountId,
        if (driveFolderId != null && driveFolderId!.isNotEmpty)
          'driveFolderId': driveFolderId,
        if (driveFolderName != null && driveFolderName!.isNotEmpty)
          'driveFolderName': driveFolderName,
        if (driveDisplayPath != null && driveDisplayPath!.isNotEmpty)
          'driveDisplayPath': driveDisplayPath,
      };

  static DownloadDestination fromJson(Object? raw) {
    if (raw is! Map) return const DownloadDestination.local();
    final typeStr = raw['type'];
    if (typeStr == DownloadDestinationType.googleDrive.name) {
      final accountId = (raw['accountId'] ?? '').toString().trim();
      final folderId = (raw['driveFolderId'] ?? '').toString().trim();
      if (accountId.isNotEmpty && folderId.isNotEmpty) {
        final name = (raw['driveFolderName'] ?? '').toString().trim();
        final display = (raw['driveDisplayPath'] ?? '').toString().trim();
        return DownloadDestination.googleDrive(
          accountId: accountId,
          driveFolderId: folderId,
          driveFolderName: name.isEmpty ? folderId : name,
          displayPath: display.isEmpty ? null : display,
        );
      }
    }
    final localDir = (raw['localDir'] ?? '').toString().trim();
    return DownloadDestination.local(localDir.isEmpty ? null : localDir);
  }
}
