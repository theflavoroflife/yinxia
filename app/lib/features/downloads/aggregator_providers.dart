// 免登录聚合搜索的 Riverpod 装配（复用 qqMusicHttpTransportProvider，零 dart:io）。
library;

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/models/json.dart' show asString;
import '../library/providers.dart';
import '../settings/providers.dart' show appInfoProvider;
import '../sources/providers.dart';
import 'aggregator_client.dart';
import 'aggregator_download_pipeline.dart';
import 'providers.dart' show downloadSettingsProvider;
import 'qq_music_providers.dart' show qqMusicHttpTransportProvider;

final aggregatorClientProvider = Provider<AggregatorClient>((ref) {
  final http = ref.watch(qqMusicHttpTransportProvider);
  return AggregatorClient(get: http.get, post: http.post);
});

final aggregatorDownloadPipelineProvider =
    Provider<AggregatorDownloadPipeline>((ref) {
  return AggregatorDownloadPipeline(
    client: ref.read(aggregatorClientProvider),
    http: ref.read(qqMusicHttpTransportProvider),
    dataDir: () async =>
        asString((await ref.read(appInfoProvider.future))['dataDir']),
    defaultDownloadDir: () async =>
        (await ref.read(downloadSettingsProvider.future)).dir ?? '',
    accounts: ref.read(accountRepositoryProvider),
    library: ref.read(libraryRepositoryProvider),
    scanner: () => ref.read(remoteScannerProvider.future),
    offlineCache: () => ref.read(offlineCacheProvider.future),
    onLibraryUpdated: () => ref.invalidate(libraryRootsProvider),
    onCacheUpdated: () {
      ref.invalidate(cachedTrackIdsProvider);
      ref.invalidate(offlineCacheStatsProvider);
    },
  );
});
