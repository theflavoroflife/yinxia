// 网页端占位：网页版不内置 QQ 音乐下载器。
library;

import 'qq_music_download_queue.dart';

class DriveUploadPipeline {
  DriveUploadPipeline({
    Object? client,
    Object? http,
    Object? loadCookie,
    Object? dataDir,
    Object? defaultDownloadDir,
    Object? accounts,
    Object? library,
    Object? scanner,
    Object? offlineCache,
    Object? isMetered,
    Object? wifiOnlyUpload,
    Object? onLibraryUpdated,
    Object? onCacheUpdated,
  });

  Future<void> execute(QqDownloadTask task, QqTaskReporter reporter) async {
    reporter.onStage(
      status: QqDownloadStatus.failed,
      message: '网页端不支持内置下载',
    );
  }
}
