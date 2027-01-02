// design.md §19.4、§19.7、§19.8：音乐源仓库、扫描和播放的依赖注入。
import 'dart:async';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../config/app_config.dart' show StreamQualityMode;
import '../../core/ffi/core_methods.dart';
import '../../config/providers.dart' show appConfigProvider;
import '../../playback/smart_playback_router.dart';
import '../../platform/yx_platform.dart';
import '../downloads/aggregator_providers.dart' show aggregatorClientProvider;
import '../downloads/qq_music_client.dart' show QqAudioQuality;
import '../downloads/qq_music_providers.dart'
    show qqMusicClientProvider, qqMusicCookieProvider;
import '../library/providers.dart';
import '../playlist/online_favorites.dart' show isSameSongRecording;
import '../settings/providers.dart' show appInfoProvider;
import '../../platform/android_storage.dart' show meteredNetworkProvider;
import 'account_repository.dart';
import 'credential_store.dart';
import 'offline_cache.dart';
import 'remote_scanner.dart';
import 'stream_variant.dart';
import 'track_resolver.dart';

final accountRepositoryProvider = Provider<AccountRepository>((ref) {
  // 代理设置在每次建连接时现读（ProxyRules），所以这里只要拿到配置对象，
  // 不用盯着它变。
  final config = ref.watch(appConfigProvider);
  final accounts = AccountRepository.production(
      ref.watch(coreClientProvider), SecureCredentialStore(),
      proxySettings: () => config.proxySettings);
  ref.onDispose(accounts.close);
  return accounts;
});

final storageAccountsProvider = FutureProvider.autoDispose(
    (ref) => ref.watch(accountRepositoryProvider).list());

/// 这台设备能不能连 Google Drive：Windows / Android / iOS 均支持（统一走桌面 OAuth
/// JSON + PKCE，Android 走系统浏览器、不依赖 Google Play 服务；iOS 走系统授权窗口）。
/// 别的平台没有授权实现，不显示入口。
final googleDriveSupportedProvider = FutureProvider<bool>((ref) async {
  return YxPlatform.isWindows || YxPlatform.isAndroid || YxPlatform.isIOS;
});

/// 这个构建能不能连百度网盘：看带没带应用配置（AppKey / SecretKey / 应用名，
/// design.md §19.2 #25）。没带的构建不显示入口。
final baiduSupportedProvider = Provider<bool>(
    (ref) => ref.watch(accountRepositoryProvider).baiduConfigured);

final remoteScannerProvider = FutureProvider((ref) async {
  final core = ref.watch(coreClientProvider);
  final info = await core.call(CoreMethods.appInfo);
  return RemoteScanner(core, info['dataDir'] as String);
});

/// 当前会话的缓存父目录。保存新设置后等重启再切换文件与索引。
final activeOfflineCacheDirProvider = Provider<String>(
  (ref) => ref.watch(appConfigProvider).offlineCacheDir,
);

final streamVariantCatalogProvider = Provider<StreamVariantCatalog>(
  (ref) => StreamVariantCatalog(),
);

final offlineCacheProvider = FutureProvider<OfflineCache>((ref) async {
  final info = ref.watch(appInfoProvider.future);
  final config = ref.watch(appConfigProvider);
  final core = ref.watch(coreClientProvider);
  final library = ref.watch(libraryRepositoryProvider);
  final accounts = ref.watch(accountRepositoryProvider);
  final variants = ref.watch(streamVariantCatalogProvider);
  final isMetered = ref.read(meteredNetworkProvider);
  final parentDirectory = ref.watch(activeOfflineCacheDirProvider);
  final dataDir = (await info)['dataDir'] as String;
  final cache = OfflineCache(
    core: core,
    library: library,
    accounts: accounts,
    dataDir: dataDir,
    parentDirectory: parentDirectory,
    maxBytes: config.cacheMaxBytes,
    wifiOnly: config.downloadWifiOnly,
    isMetered: isMetered,
    resolveDownloadRemote: (track, root, provider) async {
      if (root.kind != 'gdrive' ||
          root.accountId == null ||
          track.locator == null ||
          track.locator!.isEmpty) {
        return null;
      }
      final mode = ref.read(appConfigProvider).playbackStreamQuality;
      final metered =
          mode == StreamQualityMode.auto ? await isMetered() : false;
      if (!shouldUseStreamVariant(mode: mode, isMetered: metered)) return null;
      return variants.lookup(root.accountId!, provider, track.locator!);
    },
  );
  await cache.reconcile();
  return cache;
});

final cachedTrackIdsProvider = FutureProvider<Set<String>>((ref) async {
  final cache = await ref.watch(offlineCacheProvider.future);
  return (await cache.list())
      .map((row) => row['trackId'] as String? ?? '')
      .where((id) => id.isNotEmpty)
      .toSet();
});

final offlineCacheStatsProvider = FutureProvider.autoDispose((ref) async {
  final cache = await ref.watch(offlineCacheProvider.future);
  return cache.stats();
});

final smartPlaybackRouterProvider = Provider<SmartPlaybackRouter>((ref) {
  return SmartPlaybackRouter(
    aggregator: ref.read(aggregatorClientProvider),
    resolveQqCookie: (track) async {
      final cookie =
          (await ref.read(qqMusicCookieProvider.future).catchError((_) => ''))
              .trim();
      if (cookie.isEmpty) return null;
      final client = ref.read(qqMusicClientProvider);
      final keyword = track.displayArtist.isEmpty
          ? track.title
          : '${track.title} ${track.displayArtist}';
      final songs = await client.searchSongs(keyword, cookie: cookie, limit: 6);
      final durSec = track.durationMs > 0 ? track.durationMs ~/ 1000 : 0;
      for (final s in songs) {
        if (isSameSongRecording(
          titleA: track.title,
          artistA: track.displayArtist,
          durationSecA: durSec,
          titleB: s.title,
          artistB: s.artist,
          durationSecB: s.durationSec,
        )) {
          final resolved = await client.resolveDownloadUrl(
            s,
            preferredQuality: QqAudioQuality.mp3320,
            cookie: cookie,
            autoDowngrade: true,
          );
          if (resolved.url.startsWith('http')) {
            return (url: resolved.url, label: 'QQ 登录');
          }
        }
      }
      return null;
    },
  );
});

final trackResolverProvider = Provider<TrackResolver>((ref) {
  final isMetered = ref.read(meteredNetworkProvider);
  final resolver = TrackResolver(
      ref.watch(libraryRepositoryProvider),
      ref.watch(accountRepositoryProvider),
      ref.watch(offlineCacheProvider.future),
      variants: ref.watch(streamVariantCatalogProvider),
      qualityMode: () => ref.read(appConfigProvider).playbackStreamQuality,
      isMetered: isMetered,
      smartRouter: ref.watch(smartPlaybackRouterProvider),
      preferOnlineSources: () =>
          ref.read(appConfigProvider).playbackPreferOnlineSources,
      forceOriginalIds: () =>
          ref.read(appConfigProvider).playbackForceOriginalTrackIds.toSet(),
      onSourceResolved: (source) {
        ref.read(activePlaybackSourceProvider.notifier).state = source;
      },
      autoCacheOnPlay: () => ref.read(appConfigProvider).cacheAutoOnPlay,
      onCacheChanged: () {
        ref.invalidate(cachedTrackIdsProvider);
        ref.invalidate(offlineCacheStatsProvider);
      });
  ref.onDispose(() => unawaited(resolver.close()));
  return resolver;
});
