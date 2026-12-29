// 网页端的入口（design.md §23.4「网页入口怎么起来」、§24 静态云端模式、§24.9 免登录直进主界面与本机播放）。
//
// 同一份产物支持两种工作模式：
//   1. 电脑网页服务模式（§23）：打开在电脑上的音匣（如 http://192.168.1.5:8730/），
//      先问一句 GET /api/session：配对过 → 进主界面（WebCoreClient）；401 → 配对页；
//      连不上 → 连不上页（底部提供切到静态云端模式的入口）。
//   2. 静态网页模式（§24 / §24.9）：托管在 github.io（或 ?mode=drive、或编译期默认云端），
//      不需要后台服务器——**打开即进主界面**，不再被登录页拦在门外：
//        · 免登录直接选择本机音乐文件夹或音频文件播放（支持 ID3/FLAC/MP4 标签、内嵌封面与同目录 .lrc）；
//        · 本地若有上次缓存的 Google Drive 曲库快照，未登录也能零等待预览曲库/歌单/每日随机；
//        · 缓存令牌有效时后台静默续登并同步，过期或未登录时等用户点播云端歌或点「登录」再按需弹窗。
//
// 这个文件 import 了 package:web，只有网页编得了它；棘轮用例（test/web_compat_test.dart）
// 盯着它，基线是空的。
import 'dart:async';
import 'dart:convert';
import 'dart:js_interop';
import 'dart:js_interop_unsafe';
import 'dart:typed_data';
import 'dart:ui' show PlatformDispatcher;

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:web/web.dart' show console, window;

import 'config/app_config.dart';
import 'config/app_config_store.dart';
import 'config/providers.dart';
import 'l10n/yx_l10n.dart';
import 'core/cloud/browser_audio_cache.dart';
import 'core/cloud/browser_cloud_crypto.dart';
import 'core/cloud/browser_cloud_http.dart';
import 'core/cloud/browser_google_auth.dart';
import 'core/cloud/browser_local_files.dart';
import 'core/cloud/cloud_library_store.dart' show LocalBrowserTrackInput;
import 'core/cloud/cloud_mode.dart';
import 'core/cloud/drive_web_api.dart';
import 'core/cloud/drive_web_core_client.dart';
import 'core/cloud/web_audio_cache_index.dart'
    show defaultWebAudioCacheLimitBytes, detectWebDeviceName, isMobileWebClient;
import 'core/cloud/yxs_codec.dart';
import 'core/web/browser_transport.dart';
import 'core/web/web_core_client.dart';
import 'core/web/web_session.dart';
import 'features/downloads/aggregator_models.dart';
import 'features/library/providers.dart' show coreClientProvider;
import 'features/sources/stream_variant.dart'
    show kStreamVariantExt, shouldUseStreamVariant;
import 'features/sync/mailbox_layout.dart';
import 'features/webcloud/web_cloud_session.dart';
import 'playback/html_audio_backend.dart' show HtmlAudioBackend;
import 'playback/html_media_errors.dart' show htmlHttpAudioErrorMessage;
import 'playback/player_service.dart' show PlaybackAuthRequiredException;
import 'playback/track_path_resolver.dart'
    show trackPathResolverProvider, trackPrefetcherProvider;
import 'ui/app.dart';
import 'ui/settings/web_settings_page.dart'
    show unpairProvider, webCloudSyncNowProvider;
import 'ui/theme/theme.dart';
import 'ui/web/cloud_setup_page.dart' show CloudSignInResult;
import 'ui/web/cloud_sign_in_dialog.dart';
import 'ui/web/startup_pages.dart';
import 'ui/web/web_online_search_page.dart';

/// 等「配对过没有」那一句最多等这么久。
const kStartTimeout = Duration(seconds: 10);

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  // 把未捕获的 Dart 异常直接打印成可读文本，避免 dart2wasm release 只在浏览器控制台
  // 里吐出没有消息的 `Uncaught WebAssembly.Exception`。
  FlutterError.onError = (details) {
    console.error(
        '[Yinxia FlutterError] ${details.exceptionAsString()}\n${details.stack}'
            .toJS);
  };
  PlatformDispatcher.instance.onError = (error, stack) {
    console.error('[Yinxia Uncaught] $error\n$stack'.toJS);
    return true;
  };
  final base = Uri.base;
  final config = await loadAppConfig('');
  YxL10n.syncMode(
    config.locale,
    platformLocale: PlatformDispatcher.instance.locale,
  );
  const storage = BrowserCloudStorage();

  if (shouldStartCloudMode(base, savedMode: storage.savedMode)) {
    await _startCloudMode(base, config, storage);
    return;
  }

  runApp(_gateway(
    page: const _ConnectingPage(),
    mode: config.theme,
    localeMode: config.locale,
  ));
  final transport = BrowserWebTransport();
  final start = await checkSession(transport, base)
      .timeout(kStartTimeout, onTimeout: () => WebStart.unreachable);
  final address = '${base.host}${base.hasPort ? ':${base.port}' : ''}';
  switch (start) {
    case WebStart.paired:
      transport.onUnauthorized = reloadPage;
      runApp(_pairedApp(base, transport, config));
    case WebStart.unpaired:
      runApp(_gateway(
        mode: config.theme,
        localeMode: config.locale,
        page: PairingPage(
          address: address,
          onSubmit: (code, name) =>
              pairWithCode(transport, base, code, name: name),
          reload: reloadPage,
        ),
      ));
    case WebStart.unreachable:
      runApp(_gateway(
        mode: config.theme,
        localeMode: config.locale,
        page: UnreachablePage(
          address: address,
          onRetry: reloadPage,
          onUseGoogleDrive: () {
            storage.savedMode = 'drive';
            unawaited(_startCloudMode(base, config, storage));
          },
        ),
      ));
  }
}

/// 启动静态网页模式（GitHub Pages / 免登录本地播放 + Google Drive 按需直连，§24 / §24.9）。
Future<void> _startCloudMode(
  Uri base,
  AppConfig config,
  BrowserCloudStorage storage,
) async {
  const http = BrowserCloudHttpClient();
  const crypto = BrowserCloudCrypto();
  final initialClientId = kGoogleWebClientId.isNotEmpty
      ? kGoogleWebClientId
      : (storage.savedClientId ?? '');
  final initialWorkerUrl = kAuthWorkerUrl.isNotEmpty
      ? kAuthWorkerUrl
      : (storage.savedWorkerUrl ?? '');
  final auth = BrowserGoogleAuth(
    clientId: initialClientId,
    workerUrl: initialWorkerUrl,
    storage: storage,
  );
  // 尽早注册极薄音频流式代理 SW；不支持或首屏未接管时自动退化为 Blob URL。
  unawaited(auth.registerAudioServiceWorker());
  // 若配置了 Cloudflare Worker，在后台预探活 /health（2.2 秒超时）：
  // 公司等受限网络连不上 *.workers.dev 时提前记为降级，点登录或播歌时 0 延迟秒退 GIS。
  if (auth.hasWorker) {
    unawaited(auth.probeWorkerReachable());
  }

  // 消费 Cloudflare Worker OAuth 重定向带回的 #yinxia_auth=...（或错误）。
  final redirect = auth.consumeAuthRedirect();

  var inAutoRestore = false;
  final drive = DriveWebApi(
    http: http,
    accessToken: ({bool forceRefresh = false}) => auth.getAccessToken(
      forceRefresh: forceRefresh,
      allowGisPopup: !inAutoRestore,
    ),
  )..seedAppDataFolderCache(storage.readFolderCache());

  final webEnv = _detectBrowserClientEnv();
  final defaultAudioCacheLimit =
      defaultWebAudioCacheLimitBytes(isMobile: webEnv.isMobile);
  final deviceId = storage.getOrCreateDeviceId();
  final client = DriveWebCoreClient(
    drive: drive,
    http: http,
    crypto: crypto,
    deviceId: deviceId,
    deviceName: webEnv.deviceName,
    lyricsProxyBaseUrl: () => auth.canUseWorker ? auth.workerUrl : null,
  );

  // 未登录时如果本机已有上次解密保存的曲库快照，立刻离线预加载进主界面（0ms 秒进）。
  final cachedStore = storage.savedStoreCache;
  final hydratedCache = cachedStore != null &&
      client.loadLocalCache(cachedStore, allowAnyLibrary: true);
  final startSw = Stopwatch()..start();
  if (hydratedCache) {
    console.log(
        '[Yinxia Perf] instant enter from cached cloud library (${client.store.cloudTrackCount} tracks, signedIn=${auth.hasValidToken})'
            .toJS);
  }

  final navigatorKey = GlobalKey<NavigatorState>();
  late final BrowserAudioCache audioCache;
  final session = WebCloudSessionController(WebCloudSessionState(
    status: (redirect.signedIn || auth.canAutoRestore)
        ? WebCloudStatus.connecting
        : WebCloudStatus.signedOut,
    hasCachedCloudTracks: client.store.cloudTrackCount > 0,
    audioCacheLimitBytes:
        storage.savedAudioCacheLimitBytes ?? defaultAudioCacheLimit,
    lastError: redirect.error,
  ));
  audioCache = BrowserAudioCache(
    storage: storage,
    auth: auth,
    defaultLimitBytes: defaultAudioCacheLimit,
    onStatsChanged: (s) {
      session.update((cur) => cur.copyWith(
            audioCacheLimitBytes: s.limitBytes,
            cachedAudioCount: s.cachedCount,
            cachedAudioBytes: s.cachedBytes,
            browserQuotaBytes: s.browserQuotaBytes,
          ));
    },
  );
  // 尽早初始化本地音频缓存索引并在 SW 就绪后同步配置。
  unawaited(auth.registerAudioServiceWorker().then((_) => audioCache.init()));

  YxsLibraryHeader? loadedHeader;
  Future<bool>? playbackAuthInFlight;
  var durationProbeGen = 0;
  var preferBlobFallback = false;

  void persistClientCache() {
    storage.saveFolderCache(drive.exportAppDataFolderCache());
    final raw = client.exportLocalCache();
    if (raw.isNotEmpty) {
      storage.savedStoreCache = raw;
    }
  }

  Future<void> syncConnectedLibrary({
    bool silent = false,
    bool alsoScanDrive = false,
  }) async {
    if (!client.isCloudConnected) return;
    session.update((s) => s.copyWith(syncing: true, clearError: true));
    try {
      await client.syncFromDrive();
      if (alsoScanDrive) {
        final scanRes = await client.scanDriveFolders();
        console.log(
            '[Yinxia Cloud] Drive scan after sync: +${scanRes.added} ~${scanRes.updated} -${scanRes.removed} (total ${scanRes.total})'
                .toJS);
      }
      persistClientCache();
      session.update((s) => s.copyWith(
            status: WebCloudStatus.connected,
            hasCachedCloudTracks: client.store.cloudTrackCount > 0,
            syncing: false,
            clearError: true,
          ));
      console.log(
          '[Yinxia Perf] Drive sync done (${client.store.cloudTrackCount} cloud tracks) in ${startSw.elapsedMilliseconds}ms'
              .toJS);
    } on Object catch (e) {
      session.update((s) => s.copyWith(syncing: false, lastError: '$e'));
      if (!silent) rethrow;
      console.warn('[Yinxia Cloud] background sync failed: $e'.toJS);
    }
  }

  Future<void> attachAndSync(
    YxsLibraryHeader header,
    Uint8List key, {
    required bool backgroundIfCached,
  }) async {
    final alreadyHasSameLibCache = client.store.cloudTrackCount > 0 &&
        client.activeOrCachedLibraryId == header.libraryId;
    client.attachCloudLibrary(libraryId: header.libraryId, syncKey: key);
    session.update((s) => s.copyWith(
          status: WebCloudStatus.connected,
          hasCachedCloudTracks: client.store.cloudTrackCount > 0,
          clearError: true,
        ));
    if (alreadyHasSameLibCache && backgroundIfCached) {
      unawaited(syncConnectedLibrary(silent: true));
    } else {
      await syncConnectedLibrary(silent: false);
    }
  }

  Future<CloudSignInResult> loadLibraryAndTryAutoUnlock({
    bool fromAutoRestore = false,
  }) async {
    // 刷新快速路径：library.json 不可变，若本地已缓存且保存的同步密钥校验通过，
    // 省掉 4 轮串行 Drive 请求直接绑定并进入并行增量同步。
    final cachedJson = storage.savedLibraryJson;
    final saved = storage.readSavedSyncKey();
    if (cachedJson != null && cachedJson.isNotEmpty && saved != null) {
      try {
        final header = parseLibraryJson(cachedJson);
        if (saved.libraryId == header.libraryId &&
            await verifyLibraryKey(crypto, header, saved.key)) {
          loadedHeader = header;
          await attachAndSync(
            header,
            saved.key,
            backgroundIfCached: true,
          );
          return const CloudSignInResult(
              libraryFound: true, autoUnlocked: true);
        }
      } on Object {
        storage.clearLibraryCache();
      }
    }

    final libPath = MailboxLayout.libraryJson(MailboxLayout.googleSyncHome);
    final libText = await drive.readAppDataText(libPath);
    if (libText == null) {
      storage.clearLibraryCache();
      return const CloudSignInResult(libraryFound: false);
    }
    final header = parseLibraryJson(libText);
    loadedHeader = header;
    storage.savedLibraryJson = libText;
    storage.saveFolderCache(drive.exportAppDataFolderCache());

    final savedKey = storage.readSavedSyncKey();
    if (savedKey != null &&
        savedKey.libraryId == header.libraryId &&
        await verifyLibraryKey(crypto, header, savedKey.key)) {
      await attachAndSync(
        header,
        savedKey.key,
        backgroundIfCached: fromAutoRestore,
      );
      return const CloudSignInResult(libraryFound: true, autoUnlocked: true);
    }
    session.update((s) => s.copyWith(
          status: WebCloudStatus.needsPassphrase,
          clearError: true,
        ));
    return const CloudSignInResult(libraryFound: true);
  }

  Future<bool> openSignInDialog(
    BuildContext context, {
    String? reason,
  }) {
    final currentClientId = auth.clientId.isNotEmpty
        ? auth.clientId
        : (kGoogleWebClientId.isNotEmpty
            ? kGoogleWebClientId
            : (storage.savedClientId ?? ''));
    final currentWorkerUrl = auth.workerUrl.isNotEmpty
        ? auth.workerUrl
        : (kAuthWorkerUrl.isNotEmpty
            ? kAuthWorkerUrl
            : (storage.savedWorkerUrl ?? ''));
    final needsPassOnly =
        session.current.status == WebCloudStatus.needsPassphrase &&
            loadedHeader != null &&
            auth.hasValidToken;
    return showCloudSignInDialog(
      context,
      initialClientId: currentClientId,
      clientIdFromBuild: kGoogleWebClientId.isNotEmpty,
      initialWorkerUrl: currentWorkerUrl,
      workerUrlFromBuild: kAuthWorkerUrl.isNotEmpty,
      initialSignedIn: needsPassOnly,
      reason: reason,
      initialError: session.current.lastError,
      onSignInWithWorker: (workerUrl) async {
        auth.workerUrl = workerUrl;
        if (kAuthWorkerUrl.isEmpty) {
          storage.savedWorkerUrl = workerUrl;
        }
        if (!await auth.probeWorkerReachable()) {
          return false;
        }
        auth.startWorkerLogin();
        return true;
      },
      onSignIn: (clientId) async {
        auth.clientId = clientId;
        if (kGoogleWebClientId.isEmpty) {
          storage.savedClientId = clientId;
        }
        // 仅当用户手动清空了 Worker 地址时才抹掉已保存的 Worker 配置；
        // 因当前网络不可达而自动降级到 GIS 时保留地址，切回手机/家里网络可继续自动续期。
        if (auth.workerReachable != false) {
          auth.workerUrl = '';
          if (kAuthWorkerUrl.isEmpty) {
            storage.savedWorkerUrl = null;
          }
        }
        await auth.getAccessToken(forceRefresh: true, interactive: true);
        return loadLibraryAndTryAutoUnlock();
      },
      onUnlock: (passphrase, rememberKey) async {
        final header = loadedHeader;
        if (header == null) return yxTr('同步库信息还没加载完，请重新登录 Google Drive');
        final key = await unlockLibraryYxs(crypto, header, passphrase);
        if (key == null) return yxTr('同步口令不对，请重试');
        if (rememberKey) {
          storage.saveSyncKey(libraryId: header.libraryId, key: key);
        } else {
          storage.clearSyncKey();
        }
        await attachAndSync(header, key, backgroundIfCached: false);
        return null;
      },
    );
  }

  Future<String?> scanDriveFoldersInteractive(BuildContext context) async {
    final l10n = context.l10n;
    if (!client.isCloudConnected) {
      final ok = await openSignInDialog(
        context,
        reason: l10n.tr('请先登录 Google Drive 以扫描网盘里的新歌。'),
      );
      if (!ok) return null;
    } else if (!auth.hasValidToken) {
      // 优先走 Worker 静默续期；仅在无续期票据或续期失败时才弹窗登录。
      final restored = await auth.tryRestoreSession(forceProbe: true);
      if (!restored) {
        if (!context.mounted) return null;
        final ok = await openSignInDialog(
          context,
          reason: l10n.tr('请先登录 Google Drive 以扫描网盘里的新歌。'),
        );
        if (!ok) return null;
      }
    }
    session.update((s) => s.copyWith(scanningDrive: true, clearError: true));
    try {
      final res = await client.scanDriveFolders();
      if (res.hasChanges) {
        persistClientCache();
      }
      session.update((s) => s.copyWith(
            hasCachedCloudTracks: client.store.cloudTrackCount > 0,
            scanningDrive: false,
            clearError: true,
          ));
      if (res.rootsScanned == 0) {
        return l10n.tr('还没有关联的 Google Drive 音乐目录，请先在电脑或手机端添加一次 Drive 音乐文件夹。');
      }
      if (!res.hasChanges) {
        return l10n.tr(
            'Google Drive 音乐文件夹已是最新（共 {total} 首，无新增歌曲）', {'total': res.total});
      }
      final parts = <String>[
        if (res.added > 0) l10n.tr('新增 {count} 首', {'count': res.added}),
        if (res.updated > 0) l10n.tr('更新 {count} 首', {'count': res.updated}),
        if (res.removed > 0) l10n.tr('移除 {count} 首', {'count': res.removed}),
      ];
      return l10n.tr('扫描完成：{summary}（共 {total} 首）', {
        'summary': parts.join(l10n.tr('，')),
        'total': res.total,
      });
    } on Object catch (e) {
      session.update((s) => s.copyWith(scanningDrive: false, lastError: '$e'));
      rethrow;
    }
  }

  /// 点播 Google Drive 云端曲目时若未登录或 token 已过期，按需触发登录：
  /// 已有 Client ID 且记住同步密钥时一步直弹 Google 登录窗，否则弹登录/口令对话框。
  Future<bool> ensureCloudReadyForPlayback() {
    if (client.isCloudConnected && auth.hasValidToken) {
      return Future.value(true);
    }
    final existing = playbackAuthInFlight;
    if (existing != null) return existing;
    return playbackAuthInFlight = () async {
      // 1. 若配置了 Worker 且持有续期票据，先探测 Worker 可达性再静默换新令牌。
      if (auth.hasWorker && auth.hasRefreshTicket) {
        if (await auth.probeWorkerReachable()) {
          final ok = await auth.tryRestoreSession();
          if (ok) {
            if (client.isCloudConnected) {
              session.update((s) => s.copyWith(
                    status: WebCloudStatus.connected,
                    clearError: true,
                  ));
              return true;
            }
            final res =
                await loadLibraryAndTryAutoUnlock(fromAutoRestore: true);
            if (res.autoUnlocked) return true;
          }
        }
      } else if (auth.canAutoRestore) {
        final ok = await auth.tryRestoreSession();
        if (ok) {
          if (client.isCloudConnected) {
            session.update((s) => s.copyWith(
                  status: WebCloudStatus.connected,
                  clearError: true,
                ));
            return true;
          }
          final res = await loadLibraryAndTryAutoUnlock(fromAutoRestore: true);
          if (res.autoUnlocked) return true;
        }
      }

      // 2. 未配 Worker 或当前网络 Worker 不可达（已自动降级），且有 Client ID + 已记住同步密钥：
      //    直接弹一次 Google GIS 授权窗即可续播（不跳转报错页）。
      if (auth.hasWorker && auth.workerReachable == null) {
        await auth.probeWorkerReachable();
      }
      final hasDirectGis = !auth.canUseWorker && auth.clientId.isNotEmpty;
      final savedKey = storage.readSavedSyncKey();
      if (hasDirectGis && savedKey != null) {
        try {
          session.update((s) => s.copyWith(
                status: WebCloudStatus.connecting,
                clearError: true,
              ));
          await auth.getAccessToken(forceRefresh: true, interactive: true);
          if (client.isCloudConnected) {
            session.update((s) => s.copyWith(
                  status: WebCloudStatus.connected,
                  clearError: true,
                ));
            return true;
          }
          final res = await loadLibraryAndTryAutoUnlock(fromAutoRestore: true);
          if (res.autoUnlocked) return true;
        } on Object catch (e) {
          session.update((s) => s.copyWith(
                status: WebCloudStatus.signedOut,
                lastError: '$e',
              ));
          return false;
        }
      }

      // 3. 需要填配置、首次登录或输入同步口令：在主界面上方弹出对话框。
      final ctx = navigatorKey.currentContext;
      if (ctx == null || !ctx.mounted) return false;
      return openSignInDialog(
        ctx,
        reason: ctx.tr('播放 Google Drive 云端曲目需要先登录 Google Drive。'),
      );
    }()
        .whenComplete(() => playbackAuthInFlight = null);
  }

  /// 后台异步探测尚未拿到时长的本机音频（MP3/OGG/WAV 等），2 路并发不卡界面。
  void scheduleLocalDurationProbe(List<String> trackIds) {
    final pending = <({String id, String url})>[];
    for (final id in trackIds) {
      final url = client.localAudioUrlOf(id);
      if (url == null || url.isEmpty) continue;
      final t = client.store.getTrack(id)['track'] as Map<String, dynamic>;
      if ((t['durationMs'] as num? ?? 0) <= 0) {
        pending.add((id: id, url: url));
      }
    }
    if (pending.isEmpty) return;
    final gen = durationProbeGen;
    unawaited(() async {
      var next = 0;
      var updatedSinceNotify = 0;
      final workers = pending.length < 2 ? pending.length : 2;
      await Future.wait([
        for (var w = 0; w < workers; w++)
          () async {
            while (gen == durationProbeGen) {
              final idx = next++;
              if (idx >= pending.length) break;
              final item = pending[idx];
              final ms = await probeAudioDurationMs(item.url);
              if (gen != durationProbeGen) break;
              if (ms > 0 &&
                  client.updateLocalTrackDuration(
                    item.id,
                    ms,
                    emitEvent: false,
                  )) {
                updatedSinceNotify++;
                if (updatedSinceNotify >= 8) {
                  updatedSinceNotify = 0;
                  client.notifyLibraryChanged();
                }
              }
            }
          }(),
      ]);
      if (gen == durationProbeGen && updatedSinceNotify > 0) {
        client.notifyLibraryChanged();
      }
    }());
  }

  Future<int> importLocal(
      Future<List<LocalBrowserTrackInput>> Function() pick) async {
    session.update((s) => s.copyWith(importingLocal: true));
    try {
      final picked = await pick();
      if (picked.isEmpty) return 0;
      final res = client.addLocalTracks(picked);
      for (final oldUrl in res.revokedUrls) {
        revokeObjectUrl(oldUrl);
      }
      session.update((s) => s.copyWith(
            localTrackCount: client.store.localTrackCount,
          ));
      scheduleLocalDurationProbe(res.trackIds);
      return res.trackIds.length;
    } finally {
      session.update((s) => s.copyWith(importingLocal: false));
    }
  }

  Future<void> clearLocalTracks() async {
    durationProbeGen++;
    final urls = client.clearLocalTracks();
    for (final url in urls) {
      revokeObjectUrl(url);
    }
    session.update((s) => s.copyWith(localTrackCount: 0));
  }

  Future<void> signOutCloud() async {
    await client.flushChanges().catchError((Object _) {});
    storage.clearSyncKey();
    storage.clearLibraryCache();
    auth.signOut();
    await audioCache.clearAll();
    loadedHeader = null;
    client.detachCloudLibrary(clearCloudTracks: true);
    session.update((s) => s.copyWith(
          status: WebCloudStatus.signedOut,
          hasCachedCloudTracks: false,
          syncing: false,
          clearError: true,
        ));
  }

  final actions = WebCloudActions(
    openSignInDialog: openSignInDialog,
    pickLocalFolder: () => importLocal(pickLocalAudioFolder),
    pickLocalFiles: () => importLocal(pickLocalAudioFiles),
    clearLocalTracks: clearLocalTracks,
    syncNow: (context) async {
      if (!client.isCloudConnected) {
        final ok = await openSignInDialog(
          context,
          reason: context.tr('请先登录 Google Drive 以同步云端曲库与歌单。'),
        );
        if (!ok) return;
      } else if (!auth.hasValidToken) {
        // 优先走 Worker 静默续期；仅在无续期票据或续期失败时才弹窗登录。
        final restored = await auth.tryRestoreSession(forceProbe: true);
        if (!restored) {
          if (!context.mounted) return;
          final ok = await openSignInDialog(
            context,
            reason: context.tr('请先登录 Google Drive 以同步云端曲库与歌单。'),
          );
          if (!ok) return;
        }
      }
      await syncConnectedLibrary(silent: false, alsoScanDrive: true);
    },
    signOut: signOutCloud,
    scanDriveFolders: scanDriveFoldersInteractive,
    setAudioCacheLimit: audioCache.setLimitBytes,
    clearAudioCache: audioCache.clearAll,
  );

  // Service Worker 音频代理播放失败时的分级自愈（不再任何报错就永久锁死 Blob 降级，
  // 也不把 401/403/404/502 统统误报为「不支持格式」）：
  //   1. SW 上报 HTTP 401（令牌过期）：先强制静默续期并同步新 token 给 SW，原流式地址重试；
  //   2. 失败的是省流 .m4a 副本（如 404 或损坏）：自动无缝回退到对应的 Google Drive 原文件；
  //   3. SW 上报明确 403/404/429/5xx：直接返回对应人话错误，不误导为格式不支持；
  //   4. 其余情形（如 iOS WKWebView 媒体进程绕过 SW）：回退本地 Cache / Blob URL 重试；
  //      仅移动端才记住 preferBlobFallback，PC Chrome 保持流式秒播。
  HtmlAudioBackend.fallbackUriResolver = (failedUri) async {
    final parsed = _parseDriveSwAudioUri(failedUri);
    if (parsed == null) return null;
    final swError = audioCache.consumeRecentSwError(parsed.fileId);

    // 1. 401 令牌失效：优先静默续期并重新推给 SW，继续走流式播放。
    if (swError?.status == 401) {
      auth.clearCachedToken();
      var refreshed = false;
      if (auth.canAutoRestore) {
        refreshed = await auth.tryRestoreSession(forceProbe: true);
      }
      if (!refreshed) {
        try {
          await auth.getAccessToken(forceRefresh: true, interactive: false);
          refreshed = auth.hasValidToken;
        } on Object {
          refreshed = false;
        }
      }
      if (refreshed && auth.hasValidToken) {
        final retryUrl = await auth.resolveAudioUrl(
          parsed.fileId,
          drive,
          format: parsed.format,
          preferBlob: preferBlobFallback,
          onDownloadedFallback: (bytes, mime) =>
              audioCache.putBytes(parsed.fileId, bytes, mime),
        );
        if (retryUrl != null && retryUrl.isNotEmpty) {
          final sep = retryUrl.contains('?') ? '&' : '?';
          return (
            uri: retryUrl.startsWith('blob:')
                ? retryUrl
                : '$retryUrl${sep}retry=1',
            error: null,
          );
        }
      }
      return (uri: null, error: htmlHttpAudioErrorMessage(401));
    }

    // 2. 若失败的是省流 .m4a 副本，自动无缝回退到对应的原始音频文件重试一次。
    final original = client.originalInfoForVariant(parsed.fileId);
    if (original != null) {
      console.warn(
          '[Yinxia Audio] stream variant failed (${swError?.status ?? 'decode'}), falling back to original ${original.fileId}'
              .toJS);
      final cachedOrig = await audioCache.readCachedBlobUrl(original.fileId);
      if (cachedOrig != null && cachedOrig.isNotEmpty) {
        return (uri: cachedOrig, error: null);
      }
      if (client.isCloudConnected && auth.hasValidToken) {
        try {
          final origUrl = await auth.resolveAudioUrl(
            original.fileId,
            drive,
            format: original.format,
            size: original.size,
            preferBlob: preferBlobFallback,
            onDownloadedFallback: (bytes, mime) =>
                audioCache.putBytes(original.fileId, bytes, mime),
          );
          if (origUrl != null && origUrl.isNotEmpty) {
            return (uri: origUrl, error: null);
          }
        } on Object {
          // 继续走下方错误回传。
        }
      }
    }

    // 3. SW 明确上报了上游 HTTP 错误（403 / 404 / 429 / 5xx）：直接反馈真实原因，
    //    既不误导成「格式不支持」，也不永久污染 preferBlobFallback。
    if (swError != null) {
      return (uri: null, error: htmlHttpAudioErrorMessage(swError.status));
    }

    // 4. 无上游 HTTP 错误（多为 iOS WKWebView 绕过 SW 或流式 206 兼容问题）：
    //    仅在移动端记住 preferBlobFallback，PC 桌面浏览器只对当前曲目单次降级 Blob。
    if (webEnv.isMobile) {
      preferBlobFallback = true;
    }
    final fromCache = await audioCache.readCachedBlobUrl(parsed.fileId);
    if (fromCache != null && fromCache.isNotEmpty) {
      return (uri: fromCache, error: null);
    }
    if (!client.isCloudConnected || !auth.hasValidToken) {
      final ready = await ensureCloudReadyForPlayback();
      if (!ready) {
        return (uri: null, error: htmlHttpAudioErrorMessage(401));
      }
    }
    final blobUrl = await auth.downloadAudioAsBlobUrl(
      parsed.fileId,
      drive,
      format: parsed.format,
      onDownloaded: (bytes, mime) =>
          audioCache.putBytes(parsed.fileId, bytes, mime),
    );
    return (uri: blobUrl, error: null);
  };

  // 立刻进入音匣主界面：零登录墙、零启动阻塞。
  runApp(_cloudApp(
    client: client,
    drive: drive,
    auth: auth,
    audioCache: audioCache,
    config: config,
    navigatorKey: navigatorKey,
    session: session,
    actions: actions,
    isMobileBrowser: webEnv.isMobile,
    shouldPreferBlob: () => preferBlobFallback,
    ensureCloudReadyForPlayback: ensureCloudReadyForPlayback,
    aggregatorApi: _WorkerAggregatorApi(
      http: http,
      getWorkerUrl: () {
        if (auth.workerUrl.trim().isNotEmpty) return auth.workerUrl;
        if (kAuthWorkerUrl.trim().isNotEmpty) return kAuthWorkerUrl;
        return storage.savedWorkerUrl ?? '';
      },
      saveWorkerUrl: (url) {
        auth.workerUrl = url;
        storage.savedWorkerUrl = url;
      },
    ),
    onManualSync: () => syncConnectedLibrary(silent: false),
    onSignOut: signOutCloud,
  ));

  // 若刚从 Worker OAuth 回调回来，或本地已有有效令牌/续期票据，在后台静默恢复连接并同步。
  if (redirect.signedIn || auth.canAutoRestore) {
    unawaited(() async {
      inAutoRestore = true;
      try {
        final restored = await (redirect.signedIn
                ? Future<bool>.value(true)
                : auth.tryRestoreSession(forceProbe: true))
            .timeout(const Duration(seconds: 15));
        if (!restored) {
          session.update((s) => s.copyWith(status: WebCloudStatus.signedOut));
          return;
        }
        final res = await loadLibraryAndTryAutoUnlock(fromAutoRestore: true)
            .timeout(const Duration(seconds: 35));
        if (res.autoUnlocked) return;
        if (res.libraryFound) {
          session.update(
            (s) => s.copyWith(status: WebCloudStatus.needsPassphrase),
          );
          if (redirect.signedIn) {
            // 刚从 OAuth 跳转回来需要输口令：等首帧就绪后自动弹出输口令框。
            WidgetsBinding.instance.addPostFrameCallback((_) {
              final ctx = navigatorKey.currentContext;
              if (ctx != null && ctx.mounted) {
                unawaited(openSignInDialog(ctx));
              }
            });
          }
        } else {
          session.update((s) => s.copyWith(
                status: WebCloudStatus.signedOut,
                lastError: yxTr(
                  'Google Drive 里还没有音匣同步库。'
                  '请先在电脑或手机版音匣的「设置 → 同步」里启用 Google Drive 网盘同步并跑完一轮。',
                ),
              ));
        }
      } on Object catch (e) {
        console.warn('[Yinxia Cloud] background auto-restore failed: $e'.toJS);
        auth.clearCachedToken();
        session.update((s) => s.copyWith(
              status: WebCloudStatus.signedOut,
              lastError:
                  e is TimeoutException ? yxTr('自动恢复登录超时，可随时手动点击登录') : '$e',
            ));
      } finally {
        inAutoRestore = false;
      }
    }());
  }
}

/// 从 `/drive-audio/<fileId>[.<ext>]?mime=...` 还原出 Google Drive fileId 与格式。
({String fileId, String? format})? _parseDriveSwAudioUri(String rawUri) {
  final uri = Uri.tryParse(rawUri);
  if (uri == null) return null;
  const marker = '/drive-audio/';
  final idx = uri.path.indexOf(marker);
  if (idx < 0) return null;
  final segment = uri.path.substring(idx + marker.length);
  if (segment.isEmpty || segment.contains('/')) return null;
  var encodedId = segment;
  String? ext;
  final dot = segment.lastIndexOf('.');
  if (dot > 0 && dot < segment.length - 1) {
    final candidate = segment.substring(dot + 1).toLowerCase();
    const known = {
      'flac',
      'mp3',
      'm4a',
      'mp4',
      'aac',
      'wav',
      'ogg',
      'opus',
      'webm',
    };
    if (known.contains(candidate)) {
      encodedId = segment.substring(0, dot);
      ext = candidate;
    }
  }
  if (encodedId.isEmpty) return null;
  final fileId = Uri.decodeComponent(encodedId);
  return (fileId: fileId, format: ext);
}

/// 识别当前运行的是手机浏览器还是 PC 桌面浏览器（用于默认缓存上限与设备展示名）。
({bool isMobile, String deviceName}) _detectBrowserClientEnv() {
  var userAgent = '';
  var maxTouchPoints = 0;
  var screenMinSide = 0;
  bool? uaDataMobile;
  try {
    userAgent = window.navigator.userAgent;
    maxTouchPoints = window.navigator.maxTouchPoints;
    final w = window.screen.width;
    final h = window.screen.height;
    screenMinSide = w < h ? w : h;
    final navObj = window.navigator as JSObject;
    if (navObj.hasProperty('userAgentData'.toJS).toDart) {
      final uaData = navObj.getProperty<JSAny?>('userAgentData'.toJS);
      if (uaData != null && uaData.typeofEquals('object')) {
        final mobileProp =
            (uaData as JSObject).getProperty<JSAny?>('mobile'.toJS);
        if (mobileProp != null && mobileProp.typeofEquals('boolean')) {
          uaDataMobile = (mobileProp as JSBoolean).toDart;
        }
      }
    }
  } on Object {
    // 忽略异常，按已有字段兜底。
  }
  final isMobile = isMobileWebClient(
    userAgent: userAgent,
    uaDataMobile: uaDataMobile,
    maxTouchPoints: maxTouchPoints,
    screenMinSide: screenMinSide,
  );
  final deviceName = detectWebDeviceName(
    userAgent: userAgent,
    uaDataMobile: uaDataMobile,
    maxTouchPoints: maxTouchPoints,
  );
  return (isMobile: isMobile, deviceName: deviceName);
}

/// 重新进一次页面（配好了、解除了、会话没了、重试，都走这里）。
void reloadPage() {
  window.location.reload();
}

/// 配对过之后的主界面（§23 电脑网页服务模式）。
Widget _pairedApp(Uri base, BrowserWebTransport transport, AppConfig config) {
  return ProviderScope(
    overrides: [
      coreClientProvider.overrideWith((ref) {
        final client = WebCoreClient(base: base, transport: transport);
        ref.onDispose(client.dispose);
        return client;
      }),
      appConfigProvider.overrideWithValue(config),
      themeModeProvider.overrideWith((_) => config.theme),
      localeModeProvider.overrideWith((_) => config.locale),
      unpairProvider.overrideWithValue(() async {
        await unpairBrowser(transport, base);
        reloadPage();
      }),
    ],
    child: const YinxiaApp(),
  );
}

/// 静态网页模式的主界面（§24 / §24.9 / §24.10：免登录本地音乐 + 本地音频缓存 + Google Drive 按需直连）。
Widget _cloudApp({
  required DriveWebCoreClient client,
  required DriveWebApi drive,
  required BrowserGoogleAuth auth,
  required BrowserAudioCache audioCache,
  required AppConfig config,
  required GlobalKey<NavigatorState> navigatorKey,
  required WebCloudSessionController session,
  required WebCloudActions actions,
  required bool isMobileBrowser,
  required bool Function() shouldPreferBlob,
  required Future<bool> Function() ensureCloudReadyForPlayback,
  required WebAggregatorApi aggregatorApi,
  required Future<void> Function() onManualSync,
  required Future<void> Function() onSignOut,
}) {
  var prefetchGen = 0;
  String? prefetchInFlightFileId;

  String mimeForAudioFormat(String? format) =>
      switch ((format ?? '').toLowerCase()) {
        'flac' => 'audio/flac',
        'mp3' => 'audio/mpeg',
        'm4a' || 'mp4' || 'aac' => 'audio/mp4',
        'wav' => 'audio/wav',
        'ogg' || 'opus' => 'audio/ogg',
        'webm' => 'audio/webm',
        _ => 'application/octet-stream',
      };

  return ProviderScope(
    overrides: [
      coreClientProvider.overrideWith((ref) {
        ref.onDispose(client.dispose);
        return client;
      }),
      appConfigProvider.overrideWithValue(config),
      themeModeProvider.overrideWith((_) => config.theme),
      localeModeProvider.overrideWith((_) => config.locale),
      webCloudSessionProvider.overrideWith((ref) => session),
      webCloudActionsProvider.overrideWithValue(actions),
      trackPrefetcherProvider.overrideWithValue((
        prefetch: (trackId) async {
          final gen = ++prefetchGen;
          if (trackId.isEmpty || client.isLocalTrack(trackId)) return;
          if (audioCache.effectiveLimitBytes <= 0) return;
          if (!client.isCloudConnected || !auth.hasValidToken) return;

          final fileId = client.fileIdOf(trackId);
          if (fileId == null || fileId.isEmpty) return;
          final format = client.formatOf(trackId);
          final size = client.sizeOf(trackId);
          final qualityMode = config.playbackStreamQuality;
          final useVariant = shouldUseStreamVariant(
            mode: qualityMode,
            isMetered: isMobileBrowser,
          );
          final variant = client.streamVariantOf(fileId);
          final targetFileId =
              (useVariant && variant != null) ? variant.id : fileId;
          final targetFormat =
              (useVariant && variant != null) ? kStreamVariantExt : format;
          final targetSize = (useVariant && variant != null && variant.size > 0)
              ? variant.size
              : size;

          // 手机浏览器下无省流副本且原文件 > 12 MB 时不提前预缓存，避免白烧流量。
          if (isMobileBrowser &&
              targetSize > 12 * 1024 * 1024 &&
              qualityMode != StreamQualityMode.saver) {
            return;
          }
          if (targetSize > 0 && targetSize > audioCache.effectiveLimitBytes) {
            return;
          }
          if (audioCache.mayHaveCached(targetFileId) &&
              await audioCache.hasCachedFile(targetFileId)) {
            return;
          }
          if (gen != prefetchGen || prefetchInFlightFileId == targetFileId) {
            return;
          }
          prefetchInFlightFileId = targetFileId;
          try {
            final bytes = await drive.downloadFileBytes(targetFileId);
            if (gen != prefetchGen) return;
            await audioCache.putBytes(
              targetFileId,
              bytes,
              mimeForAudioFormat(targetFormat),
            );
            console.log(
                '[Yinxia Prefetch] cached next track $targetFileId (${bytes.length} bytes)'
                    .toJS);
          } on Object {
            // 后台预缓存失败静默忽略，不影响当前播放。
          } finally {
            if (prefetchInFlightFileId == targetFileId) {
              prefetchInFlightFileId = null;
            }
          }
        },
        cancel: () {
          prefetchGen++;
        },
      )),
      trackPathResolverProvider.overrideWithValue((
        trackId, {
        bool interactive = true,
      }) async {
        // 1. 浏览器免登录导入的本机音频：直接返回 Blob URL，零网络请求。
        final localUrl = client.localAudioUrlOf(trackId);
        if (localUrl != null && localUrl.isNotEmpty) return localUrl;

        // 2. Google Drive 云端音频：按音质策略决定目标文件（原文件或省流 .m4a），
        //    并优先命中浏览器本地 Cache Storage（免登录 0 流量秒播）。
        final fileId = client.fileIdOf(trackId);
        if (fileId == null || fileId.isEmpty) return null;
        final format = client.formatOf(trackId);
        final size = client.sizeOf(trackId);
        final qualityMode = config.playbackStreamQuality;
        final useVariant = shouldUseStreamVariant(
          mode: qualityMode,
          isMetered: isMobileBrowser,
        );
        final variant = client.streamVariantOf(fileId);
        final targetFileId =
            (useVariant && variant != null) ? variant.id : fileId;
        final targetFormat =
            (useVariant && variant != null) ? kStreamVariantExt : format;
        final targetSize = (useVariant && variant != null && variant.size > 0)
            ? variant.size
            : size;
        final preferBlob = shouldPreferBlob();

        Future<String?> tryCached(
          String candidateId, {
          String? candidateFormat,
          int candidateSize = 0,
        }) async {
          if (!audioCache.mayHaveCached(candidateId) ||
              !await audioCache.hasCachedFile(candidateId)) {
            return null;
          }
          if (!preferBlob) {
            final swUrl = await auth.buildCachedSwAudioUrl(
              candidateId,
              format: candidateFormat,
              size: candidateSize,
            );
            if (swUrl != null) return swUrl;
          }
          return audioCache.readCachedBlobUrl(candidateId);
        }

        // 先查目标版本缓存；若未命中且允许复用另一版本缓存（非强制原音质时可复
        // 用已缓存的原文件或省流副本），做到「听过即 0 流量」。
        final directHit = await tryCached(
          targetFileId,
          candidateFormat: targetFormat,
          candidateSize: targetSize,
        );
        if (directHit != null) return directHit;
        if (targetFileId != fileId) {
          final origHit = await tryCached(
            fileId,
            candidateFormat: format,
            candidateSize: size,
          );
          if (origHit != null) return origHit;
        } else if (qualityMode != StreamQualityMode.original &&
            variant != null) {
          final varHit = await tryCached(
            variant.id,
            candidateFormat: kStreamVariantExt,
            candidateSize: variant.size,
          );
          if (varHit != null) return varHit;
        }

        // 3. 未命中本地缓存：
        //    - 非交互切歌/「播放全部」（interactive == false）：绝不弹窗打断；
        //      若配置了 Worker 仅尝试无感静默续期，仍未就绪则抛 skippable 异常，
        //      由 PlayerService 静默跳过未缓存曲目、继续播放已缓存或本机歌曲。
        //    - 用户主动双击/点播单曲（interactive == true）：按需弹出登录窗。
        if (!client.isCloudConnected || !auth.hasValidToken) {
          if (!interactive) {
            if (auth.canAutoRestore) {
              final restored = await auth.tryRestoreSession();
              if (restored && client.isCloudConnected && auth.hasValidToken) {
                // Worker 无感续期成功，继续正常在线播放。
              } else {
                throw PlaybackAuthRequiredException(
                  yxTr('请先登录 Google Drive 以播放云端曲目'),
                  skippable: true,
                );
              }
            } else {
              throw PlaybackAuthRequiredException(
                yxTr('请先登录 Google Drive 以播放云端曲目'),
                skippable: true,
              );
            }
          } else {
            final ready = await ensureCloudReadyForPlayback();
            if (!ready) {
              throw PlaybackAuthRequiredException(
                yxTr('请先登录 Google Drive 以播放云端曲目'),
              );
            }
          }
        }
        unawaited(audioCache.syncConfigToSw());
        return auth.resolveAudioUrl(
          targetFileId,
          drive,
          format: targetFormat,
          size: targetSize,
          preferBlob: preferBlob,
          onDownloadedFallback: (bytes, mime) =>
              audioCache.putBytes(targetFileId, bytes, mime),
        );
      }),
      webCloudSyncNowProvider.overrideWithValue(onManualSync),
      webAggregatorApiProvider.overrideWithValue(aggregatorApi),
      unpairProvider.overrideWithValue(onSignOut),
    ],
    child: YinxiaApp(navigatorKey: navigatorKey),
  );
}

Widget _gateway({
  required Widget page,
  required AppThemeMode mode,
  AppLocaleMode localeMode = AppLocaleMode.system,
}) {
  return MaterialApp(
    key: ValueKey<Type>(page.runtimeType),
    onGenerateTitle: (context) => context.tr('音匣'),
    locale: YxL10n.toFlutterLocale(localeMode),
    supportedLocales: YxL10n.supportedLocales,
    localeResolutionCallback: YxL10n.resolveSystemLocale,
    localizationsDelegates: const [
      YxL10n.delegate,
      ...GlobalMaterialLocalizations.delegates,
    ],
    theme: buildYxLightTheme(),
    darkTheme: buildYxDarkTheme(),
    themeMode: switch (mode) {
      AppThemeMode.dark => ThemeMode.dark,
      AppThemeMode.light => ThemeMode.light,
      AppThemeMode.system => ThemeMode.system,
    },
    home: page,
  );
}

class _ConnectingPage extends StatelessWidget {
  const _ConnectingPage();

  @override
  Widget build(BuildContext context) {
    return const Scaffold(
      body: Center(
        child: CircularProgressIndicator(),
      ),
    );
  }
}

class _WorkerAggregatorApi implements WebAggregatorApi {
  const _WorkerAggregatorApi({
    required this.http,
    required this.getWorkerUrl,
    required this.saveWorkerUrl,
  });

  final CloudHttpClient http;
  final String Function() getWorkerUrl;
  final void Function(String url) saveWorkerUrl;

  @override
  String get workerUrl => getWorkerUrl().trim();

  @override
  void setWorkerUrl(String url) => saveWorkerUrl(url.trim());

  @override
  bool get isConfigured => workerUrl.isNotEmpty;

  Uri _endpoint(String subPath, Map<String, String> query) {
    final root = Uri.parse(workerUrl);
    final cleanBase = root.path.replaceFirst(RegExp(r'/+$'), '');
    return root.replace(path: '$cleanBase$subPath', queryParameters: query);
  }

  @override
  Future<List<AggregatorTrack>> search(
    String keyword, {
    required Set<AggregatorSource> sources,
  }) async {
    final uri = _endpoint('/aggregator/search', {
      'q': keyword,
      'sources': sources.map((s) => s.code).join(','),
    });
    final res = await http.request('GET', uri);
    if (res.status != 200) {
      throw AggregatorException('HTTP ${res.status}');
    }
    final decoded = jsonDecode(res.bodyText);
    if (decoded is! Map<String, dynamic>) return const [];
    final raw = decoded['tracks'];
    if (raw is! List) return const [];
    return [
      for (final e in raw)
        if (e is Map)
          AggregatorTrack(
            source: AggregatorSource.values.firstWhere(
              (s) => s.code == (e['source'] ?? '').toString(),
              orElse: () => AggregatorSource.netease,
            ),
            id: (e['id'] ?? '').toString(),
            title: (e['title'] ?? '').toString(),
            artist: (e['artist'] ?? '').toString(),
            album: (e['album'] ?? '').toString(),
            durationSec: (e['durationSec'] as num?)?.toInt() ?? 0,
            ext: (e['ext'] ?? '').toString(),
            sizeBytes: (e['sizeBytes'] as num?)?.toInt() ?? 0,
            coverUrl: (e['coverUrl'] ?? '').toString(),
          ),
    ];
  }

  @override
  Future<AggregatorResolved> resolve(AggregatorTrack track) async {
    final uri = _endpoint('/aggregator/resolve', {
      'source': track.source.code,
      'id': track.id,
      if (track.title.isNotEmpty) 'title': track.title,
      if (track.artist.isNotEmpty) 'artist': track.artist,
    });
    final res = await http.request('GET', uri);
    if (res.status != 200) {
      throw AggregatorException(yxTr('未能获取播放/下载直链（该音源可能受限或暂时不可用）'));
    }
    final decoded = jsonDecode(res.bodyText);
    if (decoded is! Map<String, dynamic>) {
      throw AggregatorException(yxTr('未能获取播放/下载直链（该音源可能受限或暂时不可用）'));
    }
    final url = (decoded['url'] ?? '').toString().trim();
    if (!url.startsWith('http')) {
      throw AggregatorException(yxTr('未能获取播放/下载直链（该音源可能受限或暂时不可用）'));
    }
    return AggregatorResolved(
      url: url,
      ext: (decoded['ext'] ?? 'mp3').toString(),
      sizeBytes: (decoded['sizeBytes'] as num?)?.toInt() ?? 0,
      via: (decoded['via'] ?? track.source.code).toString(),
    );
  }
}
