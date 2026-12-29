// 网页端占位：网页端不启用内置聚合下载。
library;

import 'aggregator_models.dart';
import 'download_destination.dart';

class AggregatorDownloadResult {
  const AggregatorDownloadResult({
    required this.ok,
    required this.message,
    this.skipped = false,
  });

  final bool ok;
  final String message;
  final bool skipped;
}

class AggregatorDownloadPipeline {
  AggregatorDownloadPipeline({
    Object? client,
    Object? http,
    Object? dataDir,
    Object? defaultDownloadDir,
    Object? accounts,
    Object? library,
    Object? scanner,
    Object? offlineCache,
    Object? onLibraryUpdated,
    Object? onCacheUpdated,
  });

  Future<AggregatorDownloadResult> download(
    AggregatorTrack track, {
    required DownloadDestination destination,
    required bool autoAddDriveSource,
    required bool downloadLyrics,
    AggregatorResolved? preResolved,
    void Function(String status, double? progress)? onStatus,
  }) async =>
      const AggregatorDownloadResult(ok: false, message: '网页端不支持内置下载');
}
