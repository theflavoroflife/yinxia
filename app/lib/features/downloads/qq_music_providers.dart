// 跨端 QQ 音乐下载器 Riverpod 装配（纯 Dart 条件导出隔离 dart:io）。
library;

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../config/providers.dart';
import '../../core/models/json.dart' show asString;
import '../../platform/android_storage.dart' show meteredNetworkProvider;
import '../library/providers.dart';
import '../settings/providers.dart' show appInfoProvider;
import '../sources/providers.dart';
import 'drive_upload_pipeline.dart';
import 'providers.dart' show downloadSettingsProvider;
import 'qq_music_client.dart';
import 'qq_music_credential_store.dart';
import 'qq_music_download_queue.dart';
import 'qq_music_http.dart';

final qqMusicCredentialStoreProvider = Provider<QqMusicCredentialStore>((ref) {
  // 真实 dataDir 在异步调用时从 appInfoProvider 取出；这里用惰性包装器对外提供。
  throw StateError('请使用 qqMusicCookieProvider 读写 Cookie。');
});

final qqMusicHttpTransportProvider = Provider<QqMusicHttpTransport>((ref) {
  final transport = QqMusicHttpTransport();
  ref.onDispose(transport.close);
  return transport;
});

final qqMusicClientProvider = Provider<QqMusicClient>((ref) {
  final transport = ref.watch(qqMusicHttpTransportProvider);
  return QqMusicClient(post: transport.post, get: transport.get);
});

/// 本机已保存的 QQ 音乐 Cookie（空串 = 未登录）。
class QqMusicCookieController extends AsyncNotifier<String> {
  Future<QqMusicCredentialStore> _store() async {
    final info = await ref.read(appInfoProvider.future);
    return QqMusicCredentialStore(dataDir: asString(info['dataDir']));
  }

  @override
  Future<String> build() async => (await _store()).load();

  Future<void> save(String cookie) async {
    final store = await _store();
    await store.save(cookie);
    state = AsyncData(await store.load());
  }

  Future<void> clear() async {
    final store = await _store();
    await store.clear();
    state = const AsyncData('');
  }
}

final qqMusicCookieProvider =
    AsyncNotifierProvider<QqMusicCookieController, String>(
  QqMusicCookieController.new,
);

/// 全端共用的 QQ 音乐下载 + 直传 Google Drive 队列单例。
final qqMusicDownloadQueueProvider =
    ChangeNotifierProvider<QqMusicDownloadQueue>((ref) {
  final pipeline = DriveUploadPipeline(
    client: ref.read(qqMusicClientProvider),
    http: ref.read(qqMusicHttpTransportProvider),
    loadCookie: () => ref.read(qqMusicCookieProvider.future),
    dataDir: () async =>
        asString((await ref.read(appInfoProvider.future))['dataDir']),
    defaultDownloadDir: () async =>
        (await ref.read(downloadSettingsProvider.future)).dir ?? '',
    accounts: ref.read(accountRepositoryProvider),
    library: ref.read(libraryRepositoryProvider),
    scanner: () => ref.read(remoteScannerProvider.future),
    offlineCache: () => ref.read(offlineCacheProvider.future),
    isMetered: ref.read(meteredNetworkProvider),
    wifiOnlyUpload: () => ref.read(appConfigProvider).qqWifiOnlyUpload,
    onLibraryUpdated: () {
      ref.invalidate(libraryRootsProvider);
    },
    onCacheUpdated: () {
      ref.invalidate(cachedTrackIdsProvider);
      ref.invalidate(offlineCacheStatsProvider);
    },
  );
  return QqMusicDownloadQueue(executor: pipeline.execute, maxConcurrent: 2);
});
