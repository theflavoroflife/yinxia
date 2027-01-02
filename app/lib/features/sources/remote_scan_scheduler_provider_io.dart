// 远程音乐源定时自动扫描的原生实现（Windows / Android / iOS）。
//
// 非 autoDispose，由 AppShell 读一次常驻到退出；用户在设置页改「自动扫描开关」
// 或「扫描间隔」时 invalidate 此 provider 重建定时器。
import 'dart:async' show unawaited;
import 'dart:math' show max;

import 'package:flutter/foundation.dart' show debugPrint;
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../config/providers.dart' show appConfigProvider;
import '../../core/models/library.dart';
import '../../platform/yx_platform.dart';
import '../library/providers.dart'
    show libraryRepositoryProvider, libraryRootsProvider;
import '../sync/sync_trigger_provider.dart' show syncTriggerProvider;
import 'providers.dart' show accountRepositoryProvider, remoteScannerProvider;
import 'remote_scan_scheduler.dart';
import 'remote_scanner.dart';
import 'stream_variant_builder_io.dart' show streamVariantBuilderProvider;

/// 自动扫描是否包含该远程根目录：群晖 NAS 平常休眠，不纳入定时自动扫描，
/// 只在用户手动点「重新扫描」时扫描。
bool isAutoScannableRemoteRoot(LibraryRoot r) =>
    r.isRemote &&
    r.kind != 'synology' &&
    r.kind != 'icloud' &&
    r.enabled &&
    r.state == 'ready' &&
    r.accountId != null;

/// 依次增量扫描所有允许自动扫描的远程目录，返回汇总结果。
///
/// 由定时调度器调用；调用前应通过 [RemoteScanScheduler] 的互斥锁防并发。
Future<RemoteScanSummary> scanReadyRemoteRoots(
  Ref ref, {
  void Function(LibraryRoot root, RemoteScanProgress progress)? onProgress,
}) async {
  final library = ref.read(libraryRepositoryProvider);
  final accounts = ref.read(accountRepositoryProvider);
  final scanner = await ref.read(remoteScannerProvider.future);
  final roots = await library.roots();
  final targets =
      roots.where(isAutoScannableRemoteRoot).toList(growable: false);
  if (targets.isEmpty) return const RemoteScanSummary(skipped: true);

  var scannedRoots = 0;
  var added = 0;
  var updated = 0;
  var removed = 0;
  var failedRoots = 0;
  final scannedGdriveAccounts = <String>{};

  for (final root in targets) {
    final accountId = root.accountId!;
    try {
      final provider = await accounts.providerFor(accountId);
      final res = await scanner.scan(
        root,
        provider,
        onProgress: onProgress == null ? null : (p) => onProgress(root, p),
      );
      if (res['state'] == 'cancelled') break;
      if (res['state'] == 'done') {
        scannedRoots++;
        added += (res['added'] as num?)?.toInt() ?? 0;
        updated += (res['updated'] as num?)?.toInt() ?? 0;
        removed += (res['removed'] as num?)?.toInt() ?? 0;
        if (root.kind == 'gdrive') scannedGdriveAccounts.add(accountId);
      }
    } on Object catch (e) {
      failedRoots++;
      debugPrint('远程扫描「${root.displayName ?? root.path}」失败：$e');
    }
  }

  if (scannedRoots > 0) {
    final config = ref.read(appConfigProvider);
    config.remoteLastAutoScanAt = DateTime.now().millisecondsSinceEpoch;
    try {
      await config.save();
    } on Object {
      // 落盘失败不影响扫描结果。
    }
    ref.invalidate(libraryRootsProvider);
    if (added > 0 || updated > 0 || removed > 0) {
      ref.read(syncTriggerProvider).bump();
    }
    if (YxPlatform.isWindows && config.cacheAutoBuildStreamVariants) {
      for (final accountId in scannedGdriveAccounts) {
        unawaited(_autoBuildVariants(ref, accountId));
      }
    }
  }

  return RemoteScanSummary(
    scannedRoots: scannedRoots,
    added: added,
    updated: updated,
    removed: removed,
    failedRoots: failedRoots,
  );
}

Future<void> _autoBuildVariants(Ref ref, String accountId) async {
  try {
    final builder = await ref.read(streamVariantBuilderProvider.future);
    if (builder.isRunning(accountId)) return;
    final res = await builder.buildForAccount(
      accountId: accountId,
      pruneOrphans: true,
    );
    if (res.completed > 0 || res.pruned > 0 || res.failed > 0) {
      debugPrint(
        '远程自动扫描后省流副本同步完成：新增 ${res.completed} 首、清理失效 ${res.pruned} 首、失败 ${res.failed} 首',
      );
    }
  } on Object catch (e) {
    debugPrint('远程自动扫描后省流副本同步失败：$e');
  }
}

final remoteScanSchedulerProvider = Provider<RemoteScanScheduler?>((ref) {
  final config = ref.watch(appConfigProvider);
  // 监听根目录列表变化：纯本地用户没有远程目录时不挂后台定时器，一旦添加首个
  // 远程文件夹自动重建并启动定时增量扫描。
  final roots = ref.watch(libraryRootsProvider).valueOrNull;
  final hasReadyRemote = roots == null || roots.any(isAutoScannableRemoteRoot);
  final scheduler = RemoteScanScheduler(
    minutes: config.remoteAutoScanMinutes,
    readLastScanAtMs: () async {
      final list = await ref.read(libraryRepositoryProvider).roots();
      final ready = list.where(isAutoScannableRemoteRoot);
      if (ready.isEmpty) return 0;
      var latest = config.remoteLastAutoScanAt;
      for (final root in ready) {
        latest = max(latest, root.lastScanAt);
      }
      return latest;
    },
    runScan: () => scanReadyRemoteRoots(ref),
  );
  ref.onDispose(scheduler.dispose);
  if (config.remoteAutoScan && hasReadyRemote) {
    scheduler.start(
      initialDelay: const Duration(seconds: 10),
      lastScanAtMs:
          config.remoteLastAutoScanAt > 0 ? config.remoteLastAutoScanAt : null,
    );
  }
  return scheduler;
});
