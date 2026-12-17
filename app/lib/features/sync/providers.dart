// 同步（design.md §6.7 / §19.10.10）的 Riverpod 层。
//
// AppConfig 是可变对象、appConfigProvider 是值 provider：配对之后 token 变了，
// 这里不会自己重建——设置页在配对 / 解除配对 / 切换同步模式 / 创建或加入同步库
// 之后要 `ref.invalidate` 这组 provider（sync_engine 的注释里有写）。
import 'dart:async' show unawaited;

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../config/app_config.dart';
import '../../config/providers.dart' show appConfigProvider;
import '../../core/ffi/core_methods.dart';
import '../../core/models/sync.dart' show SyncPeer;
import '../../platform/android_storage.dart' show meteredNetworkProvider;
import '../../platform/yx_platform.dart';

import '../downloads/providers.dart' show downloadRepositoryProvider;
import '../library/providers.dart'
    show coreClientProvider, libraryRepositoryProvider;
import '../playlist/providers.dart' show playlistRepositoryProvider;
import '../settings/diagnostics.dart' show appendSyncLog;
import '../sources/credential_store.dart';
import '../sources/providers.dart' show accountRepositoryProvider;
import 'data/mailbox_key_store.dart';
import 'data/mailbox_repository.dart';
import 'data/sync_repository.dart';
import 'data/sync_server.dart';
import 'l2_sync.dart';
import 'mailbox_catalog.dart';
import 'mailbox_cleanup.dart';
import 'mailbox_engine.dart';
import 'mailbox_locations.dart';
import 'mailbox_setup.dart';
import 'mdns_discovery.dart';
import 'sync_engine.dart';
import 'sync_scheduler.dart';
import 'sync_trigger.dart';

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

// —— 网盘投递箱（design.md §19.10.10）——

final mailboxRepositoryProvider = Provider<MailboxRepository>(
  (ref) => MailboxRepository(ref.watch(coreClientProvider)),
);

/// 同步库密钥在系统安全存储里的那一条。用例换成 MemoryCredentialStore。
final mailboxKeyStoreProvider = Provider<MailboxKeyStore>(
  (ref) => CredentialMailboxKeyStore(SecureCredentialStore()),
);

/// 哪些账号是同步位置（勾了「用于同步」的那些）。
final mailboxLocationsProvider = Provider<SyncLocationSource>(
  (ref) => AccountSyncLocations(ref.watch(accountRepositoryProvider)),
);

/// 全部账号当同步位置看的样子——含没勾「用于同步」的，带不带连接（没授权的
/// `provider` 为 null）。设置页据此判断「这台设备所在的同步位置本机现在读得到
/// 吗」（mailbox_peer_hint.dart，§19.14）。每轮同步、账号变动之后设置卡
/// invalidate 它。不是网盘模式时为空列表，不碰账号。
final mailboxAllLocationsProvider =
    FutureProvider<List<SyncLocation>>((ref) async {
  if (ref.watch(appConfigProvider).syncMode != SyncMode.mailbox) {
    return const [];
  }
  return ref.watch(mailboxLocationsProvider).locations(includeUnused: true);
});

final mailboxSetupProvider = Provider<MailboxSetupApi>(
  (ref) => MailboxSetup(
    repo: ref.watch(mailboxRepositoryProvider),
    keys: ref.watch(mailboxKeyStoreProvider),
    config: ref.watch(appConfigProvider),
  ),
);

/// 向导把「用作同步位置」的勾选写回账号。向导只认 SyncLocation，这里补上
/// 账号对象（用例换成记一笔）。
final syncLocationToggleProvider =
    Provider<Future<void> Function(SyncLocation location, bool value)>(
  (ref) => (location, value) async {
    final accounts = ref.read(accountRepositoryProvider);
    final account =
        (await accounts.list()).where((a) => a.id == location.id).firstOrNull;
    if (account != null) await accounts.setUseForSync(account, value);
  },
);

/// 只在 `sync.mode = mailbox` 时存在。密钥每轮开头由引擎自己从安全存储取。
final mailboxEngineProvider = Provider<MailboxEngine?>((ref) {
  final config = ref.watch(appConfigProvider);
  if (config.syncMode != SyncMode.mailbox) return null;
  String? logsDir;
  var resolvingLogsDir = false;
  var disposed = false;
  final pendingLogs = <String>[];

  void onSyncLog(String line) {
    if (disposed) return;
    final dir = logsDir;
    if (dir != null) {
      appendSyncLog(dir, line);
      return;
    }
    if (pendingLogs.length < 64) pendingLogs.add(line);
    if (resolvingLogsDir) return;
    resolvingLogsDir = true;
    try {
      final client = ref.read(coreClientProvider);
      unawaited(
        client.call(CoreMethods.appInfo).then((info) {
          if (disposed) return;
          final dataDir = info['dataDir']?.toString() ?? '';
          if (dataDir.isEmpty) {
            pendingLogs.clear();
            return;
          }
          final resolved = '$dataDir${YxPlatform.pathSeparator}logs';
          logsDir = resolved;
          for (final entry in pendingLogs) {
            appendSyncLog(resolved, entry);
          }
          pendingLogs.clear();
        }).catchError((Object _) {
          pendingLogs.clear();
        }),
      );
    } on Object {
      pendingLogs.clear();
    }
  }

  final engine = MailboxEngine(
    repo: ref.watch(mailboxRepositoryProvider),
    locations: ref.watch(mailboxLocationsProvider),
    keys: ref.watch(mailboxKeyStoreProvider),
    config: config,
    buildCatalog: (accountId, nowMs) => buildDriveCatalog(
      ref.read(libraryRepositoryProvider),
      accountId: accountId,
      nowMs: nowMs,
    ),
    onLog: onSyncLog,
  );
  ref.onDispose(() {
    disposed = true;
    pendingLogs.clear();
    engine.dispose();
  });
  return engine;
});

/// 同步库里别的设备（设置页的设备列表）。每轮同步之后设置卡 invalidate 它；
/// 没加入同步库（或不是网盘模式）时为空列表，不碰核心。
final mailboxPeersProvider = FutureProvider<List<SyncPeer>>((ref) async {
  if (ref.watch(appConfigProvider).syncMode != SyncMode.mailbox) {
    return const [];
  }
  return ref.watch(mailboxRepositoryProvider).peers();
});

/// 本机有没有加入同步库（系统安全存储里有密钥）。设置卡据此显示「启用同步」
/// 还是状态；向导创建 / 加入 / 退出之后设置卡 invalidate 它。
final mailboxSetUpProvider = FutureProvider<bool>((ref) async {
  if (ref.watch(appConfigProvider).syncMode != SyncMode.mailbox) return false;
  return await ref.watch(mailboxSetupProvider).currentLibraryJson() != null;
});

/// 「清理旧同步数据」（§19.10.3 / §19.14）：先扫各个账号上有以前的同步库还是
/// 本机退出后留下的目录，确认后删。用例换成只记账的。
final mailboxCleanupProvider = Provider<MailboxCleanupApi>(
  (ref) => MailboxCleanup(
    repo: ref.watch(mailboxRepositoryProvider),
    setup: ref.watch(mailboxSetupProvider),
    locations: ref.watch(mailboxLocationsProvider),
  ),
);

/// 退出同步之后，本机在各同步位置上还留着自己的目录：核心还记着最后加入的
/// 同步库、系统安全存储里的密钥已经清掉、清理过之后没有再退出过。只是把模式
/// 切到「关闭」的（密钥还在）不算。设置卡据此给清理的入口。
final mailboxLeftBehindProvider = FutureProvider<bool>((ref) async {
  if (ref.watch(appConfigProvider).syncLeftoverCleaned) return false;
  if (await ref.watch(mailboxSetupProvider).currentLibraryJson() != null) {
    return false;
  }
  return (await ref.watch(mailboxRepositoryProvider).status())
      .libraryId
      .isNotEmpty;
});

/// 「本机资料变了」（§19.2 #12）：Repository 的写方法调 `bump`，10 秒后跑一轮。
/// 触发器本身不认识调度器——`syncSchedulerProvider` 建出来时把 `tick` 接上去
/// （理由见 sync_trigger.dart 文件头）。
final syncTriggerProvider = Provider<SyncTrigger>((ref) {
  final trigger = SyncTrigger();
  ref.onDispose(trigger.dispose);
  return trigger;
});

/// 定时同步（§6.7 补遗）：按 `sync.mode` 选引擎（§19.10.10）；`sync.autoSync`
/// 开着就起计时器并跑一轮（顶替「启动时同步」；网盘模式启动后等 5 秒）。
/// 非 autoDispose，壳 watch 一次就活到 App 退出。改开关 / 间隔 / 模式 / 配对
/// 状态后设置页 invalidate 它。
final syncSchedulerProvider = Provider<SyncScheduler?>((ref) {
  final config = ref.watch(appConfigProvider);
  final SyncRunner? engine;
  var initialDelay = Duration.zero;
  switch (config.syncMode) {
    case SyncMode.yinxiad:
      engine = config.syncToken.isEmpty ? null : ref.watch(syncEngineProvider);
    case SyncMode.mailbox:
      engine = ref.watch(mailboxEngineProvider);
      initialDelay = const Duration(seconds: 5);
    case SyncMode.off:
      engine = null;
  }
  if (engine == null) return null;
  final scheduler = SyncScheduler(engine, minutes: config.syncAutoSyncMinutes);
  ref.onDispose(scheduler.dispose);
  final trigger = ref.watch(syncTriggerProvider);
  trigger.run = scheduler.tick;
  ref.onDispose(() {
    if (trigger.run == scheduler.tick) trigger.run = null;
  });
  if (config.syncAutoSync) {
    scheduler.start(
      initialDelay: initialDelay,
      lastSyncAtMs:
          config.syncMode == SyncMode.mailbox ? config.syncLastSyncAt : null,
    );
  }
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
