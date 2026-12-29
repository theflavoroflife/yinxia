// 免登录聚合搜索的 Riverpod 装配（复用 qqMusicHttpTransportProvider，零 dart:io）。
library;

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/models/json.dart' show asString;
import '../library/providers.dart';
import '../settings/providers.dart' show appInfoProvider;
import '../sources/providers.dart';
import 'aggregator_client.dart';
import 'aggregator_download_pipeline.dart';
import 'aggregator_models.dart';
import 'providers.dart' show downloadSettingsProvider;
import 'qq_music_providers.dart' show qqMusicHttpTransportProvider;

/// 「在线搜歌」页跨页签切换时保留的会话状态（关键词、音源选择、结果、直链缓存与行状态）。
class AggregatorSearchSession {
  String keyword = '';
  final Set<AggregatorSource> sources = <AggregatorSource>{
    AggregatorSource.qq,
    AggregatorSource.netease,
    AggregatorSource.kugou,
    AggregatorSource.kuwo,
  };
  List<AggregatorTrack> results = const [];
  final Map<String, AggregatorResolved> resolvedCache = {};
  final Map<String, String> rowStatus = {};
  String? error;
}

final aggregatorSearchSessionProvider =
    Provider<AggregatorSearchSession>((ref) => AggregatorSearchSession());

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
