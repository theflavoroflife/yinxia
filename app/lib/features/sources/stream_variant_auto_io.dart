import 'package:flutter/foundation.dart' show debugPrint;
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../config/app_config.dart';
import '../../config/providers.dart' show appConfigProvider;
import '../../core/core_client.dart';
import '../../platform/yx_platform.dart';
import '../library/data/library_repository.dart';
import '../transcode/data/transcode_repository.dart';
import 'account_repository.dart';
import 'offline_cache.dart';
import 'stream_variant.dart' show StreamVariantCatalog;
import 'stream_variant_builder_io.dart'
    show StreamVariantBuilder, streamVariantBuilderProvider;

/// 若处于桌面（Windows）且用户开启了「扫描后自动同步省流副本」，则在后台静默
/// 增量转码新曲目并清理已删除曲目对应的失效云端副本。
Future<void> maybeAutoBuildStreamVariants(
  ProviderContainer container,
  String accountId,
) async {
  if (!YxPlatform.isWindows) return;
  if (!container.read(appConfigProvider).cacheAutoBuildStreamVariants) return;
  try {
    final builder = await container.read(streamVariantBuilderProvider.future);
    if (builder.isRunning(accountId)) return;
    final res = await builder.buildForAccount(
      accountId: accountId,
      pruneOrphans: true,
    );
    if (res.completed > 0 || res.pruned > 0 || res.failed > 0) {
      debugPrint(
        '省流副本自动同步完成：新增 ${res.completed} 首、清理失效 ${res.pruned} 首、失败 ${res.failed} 首',
      );
    }
  } on Object catch (e) {
    debugPrint('省流副本自动同步失败：$e');
  }
}

/// 启动阶段尚未建立 ProviderScope 时直接按核心实例触发一次后台增量省流副本同步。
Future<void> maybeAutoBuildStreamVariantsDirect({
  required CoreClient core,
  required Object accounts,
  required AppConfig config,
  required String dataDir,
  required String accountId,
}) async {
  if (!YxPlatform.isWindows || !config.cacheAutoBuildStreamVariants) return;
  if (accounts is! AccountRepository) return;
  try {
    final library = LibraryRepository(core);
    final cache = OfflineCache(
      core: core,
      library: library,
      accounts: accounts,
      dataDir: dataDir,
      parentDirectory: config.offlineCacheDir,
      maxBytes: config.cacheMaxBytes,
      wifiOnly: config.downloadWifiOnly,
      isMetered: () async => false,
    );
    final builder = StreamVariantBuilder(
      library: library,
      accounts: accounts,
      catalog: StreamVariantCatalog(),
      cache: Future.value(cache),
      tempRootDir: dataDir,
      transcode: TranscodeRepository(core),
      ffmpegPath: () => config.transcodeFfmpeg,
      localMirrorDir: () => config.cacheStreamVariantLocalDir,
    );
    final res = await builder.buildForAccount(
      accountId: accountId,
      pruneOrphans: true,
    );
    if (res.completed > 0 || res.pruned > 0 || res.failed > 0) {
      debugPrint(
        '启动省流副本自动同步完成：新增 ${res.completed} 首、清理失效 ${res.pruned} 首、失败 ${res.failed} 首',
      );
    }
  } on Object catch (e) {
    debugPrint('启动省流副本自动同步失败：$e');
  }
}
