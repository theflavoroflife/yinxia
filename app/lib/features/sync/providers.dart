// 同步（design.md §6.7）的 Riverpod 层。
//
// AppConfig 是可变对象、appConfigProvider 是值 provider：配对之后 token 变了，
// 这里不会自己重建——设置页在配对 / 解除配对之后要 `ref.invalidate` 这组
// provider（sync_engine 的注释里有写）。
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../config/providers.dart' show appConfigProvider;

import '../downloads/providers.dart' show downloadRepositoryProvider;
import '../library/providers.dart'
    show coreClientProvider, libraryRepositoryProvider;
import '../../platform/android_storage.dart' show meteredNetworkProvider;
import '../playlist/providers.dart' show playlistRepositoryProvider;
import 'data/sync_repository.dart';
import 'data/sync_server.dart';
import 'l2_sync.dart';
import 'mdns_discovery.dart';
import 'sync_engine.dart';
import 'sync_scheduler.dart';

final syncRepositoryProvider = Provider<SyncRepository>(
  (ref) => SyncRepository(ref.watch(coreClientProvider)),
);

/// 没填服务器地址 = null（设置页据此显示「未配置」）。用例 override 成假的。
final syncServerProvider = Provider<SyncServer?>((ref) {
  final config = ref.watch(appConfigProvider);
  if (config.syncServer.isEmpty) return null;
  final server = HttpSyncServer(
    baseUrl: config.syncServer,
    token: config.syncToken,
    pinnedFingerprint: config.syncFingerprint,
  );
  ref.onDispose(server.close);
  return server;
});

final syncEngineProvider = Provider<SyncEngine?>((ref) {
  final server = ref.watch(syncServerProvider);
  if (server == null) return null;
  final engine = SyncEngine(
    ref.watch(syncRepositoryProvider),
    server,
    ref.watch(appConfigProvider),
    // L1 一轮之后接着做 L2 的规划（随身携带的歌单 → 服务器曲库 → 入队）。计费
    // 网络下这一轮不入队（沿用 download.wifiOnly 的立场）。
    afterSync: () async {
      final l2 = ref.read(l2SyncProvider);
      if (l2 == null) return;
      final wifiOnly = ref.read(appConfigProvider).downloadWifiOnly;
      final metered = await ref.read(meteredNetworkProvider)();
      await l2.plan(isMetered: metered && wifiOnly);
    },
  );
  ref.onDispose(engine.dispose);
  return engine;
});

/// 按地址造一个**未配对**的客户端（配对时还没有 token）。抽成 provider 只为
/// 用例能换成假的——不然配对那条路在测试里会真去连网。
final syncServerFactoryProvider = Provider<SyncServer Function(String baseUrl)>(
  // 配对那一次接受任意证书（TOFU），指纹从响应里拿（sync_server.dart 文件头）。
  (ref) => (url) => HttpSyncServer(baseUrl: url, acceptAnyCertificate: true),
);

/// 定时同步（§6.7 补遗）：配对了才有；`sync.autoSync` 开着就起计时器并立刻跑
/// 一轮（顶替「启动时同步」）。非 autoDispose，壳 watch 一次就活到 App 退出。
/// 改开关 / 间隔 / 配对状态后设置页 invalidate 它。
final syncSchedulerProvider = Provider<SyncScheduler?>((ref) {
  final engine = ref.watch(syncEngineProvider);
  final config = ref.watch(appConfigProvider);
  if (engine == null || config.syncToken.isEmpty) return null;
  final scheduler = SyncScheduler(engine, minutes: config.syncAutoSyncMinutes);
  ref.onDispose(scheduler.dispose);
  if (config.syncAutoSync) scheduler.start();
  return scheduler;
});

/// 「在局域网里找 yinxiad」（design.md §6.8 mDNS）。函数而不是值：每次点刷新现找。
/// 用例 override 成固定列表。
final syncDiscoveryProvider =
    Provider<Future<List<DiscoveredServer>> Function()>(
        (ref) => () => discoverSyncServers());

/// L2 文件同步（requirements §8.4）：和同步引擎共用同一个服务器实例（token /
/// 指纹都在里面）。没配服务器 = null。
final l2SyncProvider = Provider<L2Sync?>((ref) {
  final server = ref.watch(syncServerProvider);
  if (server == null) return null;
  final planner = L2Sync(
    server,
    ref.watch(downloadRepositoryProvider),
    ref.watch(libraryRepositoryProvider),
    ref.watch(playlistRepositoryProvider),
    ref.watch(appConfigProvider),
  );
  ref.onDispose(planner.dispose);
  return planner;
});
