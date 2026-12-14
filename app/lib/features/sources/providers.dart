// design.md §19.4、§19.7、§19.8：音乐源仓库、扫描和播放的依赖注入。
import 'dart:async';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/ffi/core_methods.dart';
import '../../config/providers.dart' show appConfigProvider;
import '../../platform/yx_platform.dart';
import '../library/providers.dart';
import '../settings/providers.dart' show appInfoProvider;
import '../../platform/android_storage.dart' show meteredNetworkProvider;
import 'account_repository.dart';
import 'credential_store.dart';
import 'offline_cache.dart';
import 'remote_scanner.dart';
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

/// 这台设备能不能连 Google Drive：Windows 和 iOS 恒可以（iOS 走系统授权窗口 +
/// 桌面那套 OAuth 流程，design.md §20.4 落地注）；Android 要有 Google Play 服务，
/// 没有的机型不显示入口（design.md §19.6 的缺省策略）。别的平台没有授权实现，
/// 也不显示。
final googleDriveSupportedProvider = FutureProvider<bool>((ref) async {
  if (YxPlatform.isAndroid) {
    return ref.watch(accountRepositoryProvider).googleDriveAvailable();
  }
  return YxPlatform.isWindows || YxPlatform.isIOS;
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

final offlineCacheProvider = FutureProvider<OfflineCache>((ref) async {
  final info = ref.watch(appInfoProvider.future);
  final config = ref.watch(appConfigProvider);
  final core = ref.watch(coreClientProvider);
  final library = ref.watch(libraryRepositoryProvider);
  final accounts = ref.watch(accountRepositoryProvider);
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

final trackResolverProvider = Provider<TrackResolver>((ref) {
  final resolver = TrackResolver(
      ref.watch(libraryRepositoryProvider),
      ref.watch(accountRepositoryProvider),
      ref.watch(offlineCacheProvider.future),
      autoCacheOnPlay: () => ref.read(appConfigProvider).cacheAutoOnPlay,
      onCacheChanged: () {
        ref.invalidate(cachedTrackIdsProvider);
        ref.invalidate(offlineCacheStatsProvider);
      });
  ref.onDispose(() => unawaited(resolver.close()));
  return resolver;
});
