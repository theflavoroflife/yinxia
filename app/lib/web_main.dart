// 网页端的入口（design.md §23.4「网页入口怎么起来」、§24 静态云端模式）。
//
// 同一份产物支持两种工作模式：
//   1. 电脑网页服务模式（§23）：打开在电脑上的音匣（如 http://192.168.1.5:8730/），
//      先问一句 GET /api/session：配对过 → 进主界面（WebCoreClient）；401 → 配对页；
//      连不上 → 连不上页（底部提供切到 Google Drive 云端模式的入口）。
//   2. 静态云端模式（§24）：托管在 github.io（或 ?mode=drive、或编译期默认云端），
//      不需要后台服务器——浏览器用 Google Identity Services 登录 Google Drive，
//      用原生 Web Crypto 解密 appDataFolder 里的投递箱与 catalog.yxs，经
//      DriveWebCoreClient + drive_audio_sw.js 流式播歌并双向同步收藏和歌单。
//
// 这个文件 import 了 package:web，只有网页编得了它；棘轮用例（test/web_compat_test.dart）
// 盯着它，基线是空的。
import 'dart:async';
import 'dart:js_interop';
import 'dart:typed_data';
import 'dart:ui' show PlatformDispatcher;

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:web/web.dart' show console, window;

import 'config/app_config.dart';
import 'config/app_config_store.dart';
import 'config/providers.dart';
import 'core/cloud/browser_cloud_crypto.dart';
import 'core/cloud/browser_cloud_http.dart';
import 'core/cloud/browser_google_auth.dart';
import 'core/cloud/cloud_mode.dart';
import 'core/cloud/drive_web_api.dart';
import 'core/cloud/drive_web_core_client.dart';
import 'core/cloud/yxs_codec.dart';
import 'core/web/browser_transport.dart';
import 'core/web/web_core_client.dart';
import 'core/web/web_session.dart';
import 'features/library/providers.dart' show coreClientProvider;
import 'features/sync/mailbox_layout.dart';
import 'playback/track_path_resolver.dart' show trackPathResolverProvider;
import 'ui/app.dart';
import 'ui/settings/web_settings_page.dart'
    show unpairProvider, webCloudSyncNowProvider;
import 'ui/theme/theme.dart';
import 'ui/web/cloud_setup_page.dart';
import 'ui/web/startup_pages.dart';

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
  const storage = BrowserCloudStorage();

  if (shouldStartCloudMode(base, savedMode: storage.savedMode)) {
    await _startCloudMode(base, config, storage);
    return;
  }

  runApp(_gateway(page: const _ConnectingPage(), mode: config.theme));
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

/// 启动静态云端模式（GitHub Pages + Google Drive，design.md §24）。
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
  YxsLibraryHeader? loadedHeader;
  final isGitHubPages = base.host.toLowerCase() == 'github.io' ||
      base.host.toLowerCase().endsWith('.github.io');

  final startSw = Stopwatch()..start();
  var abortAutoRestore = false;

  void persistClientCache(DriveWebCoreClient client) {
    storage.saveFolderCache(drive.exportAppDataFolderCache());
    storage.savedStoreCache = client.exportLocalCache();
  }

  Future<void> enterCloudApp(
    YxsLibraryHeader header,
    Uint8List key, {
    bool checkAborted = false,
  }) async {
    final deviceId = storage.getOrCreateDeviceId();
    final client = DriveWebCoreClient(
      drive: drive,
      http: http,
      crypto: crypto,
      syncKey: key,
      libraryId: header.libraryId,
      deviceId: deviceId,
    );
    // 命中本地曲库快照时零等待直接进主界面，后台静默跑增量同步；首次打开才阻塞等待同步。
    final cached = storage.savedStoreCache;
    final hydrated = cached != null && client.loadLocalCache(cached);
    if (hydrated) {
      console.log(
          '[Yinxia Perf] instant enter from local cache (${client.store.trackCount} tracks) in ${startSw.elapsedMilliseconds}ms'
              .toJS);
      if (checkAborted && abortAutoRestore) return;
      runApp(_cloudApp(
        client: client,
        drive: drive,
        auth: auth,
        storage: storage,
        config: config,
        onSyncComplete: () => persistClientCache(client),
      ));
      unawaited(client.syncFromDrive().then((_) {
        persistClientCache(client);
        console.log(
            '[Yinxia Perf] background Drive sync done in ${startSw.elapsedMilliseconds}ms'
                .toJS);
      }).catchError((Object e) {
        console.warn('[Yinxia Cloud] background sync failed: $e'.toJS);
      }));
      return;
    }

    await client.syncFromDrive();
    persistClientCache(client);
    console.log(
        '[Yinxia Perf] cold Drive sync done (${client.store.trackCount} tracks) in ${startSw.elapsedMilliseconds}ms'
            .toJS);
    if (checkAborted && abortAutoRestore) return;
    runApp(_cloudApp(
      client: client,
      drive: drive,
      auth: auth,
      storage: storage,
      config: config,
      onSyncComplete: () => persistClientCache(client),
    ));
  }

  Future<CloudSignInResult> loadLibraryAndTryAutoUnlock({
    bool fromAutoRestore = false,
  }) async {
    // 刷新快速路径：library.json 不可变，若本地已缓存且保存的同步密钥校验通过，
    // 直接省掉 4 轮串行 Drive 请求，立刻进入并行拉曲库。
    if (fromAutoRestore) {
      final cachedJson = storage.savedLibraryJson;
      final saved = storage.readSavedSyncKey();
      if (cachedJson != null && cachedJson.isNotEmpty && saved != null) {
        try {
          final header = parseLibraryJson(cachedJson);
          if (saved.libraryId == header.libraryId &&
              await verifyLibraryKey(crypto, header, saved.key)) {
            loadedHeader = header;
            if (abortAutoRestore) {
              return const CloudSignInResult(libraryFound: true);
            }
            await enterCloudApp(header, saved.key, checkAborted: true);
            if (abortAutoRestore) {
              return const CloudSignInResult(libraryFound: true);
            }
            return const CloudSignInResult(
                libraryFound: true, autoUnlocked: true);
          }
        } on Object {
          // 缓存损坏或远端换库，退回向 Drive 重新读取。
          storage.clearLibraryCache();
        }
      }
    }

    final libPath = MailboxLayout.libraryJson(MailboxLayout.googleSyncHome);
    final libText = await drive.readAppDataText(libPath);
    if (fromAutoRestore && abortAutoRestore) {
      return const CloudSignInResult(libraryFound: false);
    }
    if (libText == null) {
      storage.clearLibraryCache();
      return const CloudSignInResult(libraryFound: false);
    }
    final header = parseLibraryJson(libText);
    loadedHeader = header;
    storage.savedLibraryJson = libText;
    storage.saveFolderCache(drive.exportAppDataFolderCache());
    // 若浏览器记住过同一个同步库的派生密钥且校验通过，免输口令直接进入。
    final saved = storage.readSavedSyncKey();
    if (saved != null &&
        saved.libraryId == header.libraryId &&
        await verifyLibraryKey(crypto, header, saved.key)) {
      if (fromAutoRestore && abortAutoRestore) {
        return const CloudSignInResult(libraryFound: true);
      }
      await enterCloudApp(header, saved.key, checkAborted: fromAutoRestore);
      if (fromAutoRestore && abortAutoRestore) {
        return const CloudSignInResult(libraryFound: true);
      }
      return const CloudSignInResult(libraryFound: true, autoUnlocked: true);
    }
    return const CloudSignInResult(libraryFound: true);
  }

  // 启动自动续登：
  //   1. 刚从 Worker OAuth 回调回来；或
  //   2. 缓存的 access_token 还在 1 小时有效期内；或
  //   3. 配了 Cloudflare Worker 且持有续期票据 → 静默换新令牌。
  // 命中后若本地记住了同步密钥，刷新页面直接进曲库，无需再点登录。
  // 任何一步超时或失败都立刻回落到登录页，绝不永久停在转圈页。
  var initialSignedIn = false;
  var initialError = redirect.error;
  var userCancelledAutoRestore = false;

  void showSetupPage() {
    runApp(_gateway(
      mode: config.theme,
      page: CloudSetupPage(
        initialClientId: initialClientId,
        clientIdFromBuild: kGoogleWebClientId.isNotEmpty,
        initialWorkerUrl: initialWorkerUrl,
        workerUrlFromBuild: kAuthWorkerUrl.isNotEmpty,
        initialSignedIn: initialSignedIn,
        initialError: initialError,
        onSwitchToLocal: isGitHubPages
            ? null
            : () {
                storage.savedMode = null;
                reloadPage();
              },
        onSignInWithWorker: (workerUrl) async {
          auth.workerUrl = workerUrl;
          if (kAuthWorkerUrl.isEmpty) {
            storage.savedWorkerUrl = workerUrl;
          }
          auth.startWorkerLogin();
        },
        onSignIn: (clientId) async {
          auth.clientId = clientId;
          auth.workerUrl = '';
          if (kGoogleWebClientId.isEmpty) {
            storage.savedClientId = clientId;
          }
          if (kAuthWorkerUrl.isEmpty) {
            storage.savedWorkerUrl = null;
          }
          await auth.getAccessToken(forceRefresh: true, interactive: true);
          return loadLibraryAndTryAutoUnlock();
        },
        onUnlock: (passphrase, rememberKey) async {
          final header = loadedHeader;
          if (header == null) return '同步库信息还没加载完，请重新登录 Google Drive';
          final key = await unlockLibraryYxs(crypto, header, passphrase);
          if (key == null) return '同步口令不对，请重试';
          if (rememberKey) {
            storage.saveSyncKey(libraryId: header.libraryId, key: key);
          } else {
            storage.clearSyncKey();
          }
          await enterCloudApp(header, key);
          return null;
        },
      ),
    ));
  }

  if (redirect.signedIn || auth.canAutoRestore) {
    console.log(
        '[Yinxia Cloud] trying auto-restore (redirect=${redirect.signedIn}, hasToken=${auth.hasValidToken}, hasWorker=${auth.hasWorker})'
            .toJS);
    runApp(_gateway(
      mode: config.theme,
      page: _ConnectingPage(
        message: '正在连接 Google Drive…',
        onCancel: () {
          abortAutoRestore = true;
          userCancelledAutoRestore = true;
          auth.clearCachedToken();
          showSetupPage();
        },
      ),
    ));
    inAutoRestore = true;
    try {
      final restored = await (redirect.signedIn
              ? Future<bool>.value(true)
              : auth.tryRestoreSession())
          .timeout(const Duration(seconds: 15));
      if (!abortAutoRestore && restored) {
        final res = await loadLibraryAndTryAutoUnlock(fromAutoRestore: true)
            .timeout(const Duration(seconds: 35));
        if (abortAutoRestore) return;
        if (res.autoUnlocked) return;
        if (res.libraryFound) {
          initialSignedIn = true;
        } else {
          initialError = 'Google Drive 里还没有音匣同步库。'
              '请先在电脑或手机版音匣的「设置 → 同步」里启用 Google Drive 网盘同步并跑完一轮。';
        }
      }
    } on Object catch (e) {
      console.warn('[Yinxia Cloud] auto-restore failed: $e'.toJS);
      abortAutoRestore = true;
      auth.clearCachedToken();
      initialError =
          e is TimeoutException ? '自动恢复登录超时，请重新点击登录 Google Drive' : '$e';
    } finally {
      inAutoRestore = false;
    }
    if (userCancelledAutoRestore) return;
  }

  showSetupPage();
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
      unpairProvider.overrideWithValue(() async {
        await unpairBrowser(transport, base);
        reloadPage();
      }),
    ],
    child: const YinxiaApp(),
  );
}

/// 静态云端模式的主界面（§24 Google Drive 直连）。
Widget _cloudApp({
  required DriveWebCoreClient client,
  required DriveWebApi drive,
  required BrowserGoogleAuth auth,
  required BrowserCloudStorage storage,
  required AppConfig config,
  VoidCallback? onSyncComplete,
}) {
  return ProviderScope(
    overrides: [
      coreClientProvider.overrideWith((ref) {
        ref.onDispose(client.dispose);
        return client;
      }),
      appConfigProvider.overrideWithValue(config),
      themeModeProvider.overrideWith((_) => config.theme),
      trackPathResolverProvider.overrideWithValue((trackId) async {
        final fileId = client.fileIdOf(trackId);
        if (fileId == null || fileId.isEmpty) return null;
        return auth.resolveAudioUrl(
          fileId,
          drive,
          format: client.formatOf(trackId),
          size: client.sizeOf(trackId),
        );
      }),
      webCloudSyncNowProvider.overrideWithValue(() async {
        await client.syncFromDrive();
        onSyncComplete?.call();
      }),
      unpairProvider.overrideWithValue(() async {
        await client.flushChanges().catchError((Object _) {});
        storage.clearSyncKey();
        storage.clearLibraryCache();
        auth.signOut();
        reloadPage();
      }),
    ],
    child: const YinxiaApp(),
  );
}

Widget _gateway({required Widget page, required AppThemeMode mode}) {
  return MaterialApp(
    // 显式按页面类型换 key，确保 runApp 从 _ConnectingPage 切到 CloudSetupPage
    // 时一定会重建 Navigator 首页，不会停在转圈页上。
    key: ValueKey<Type>(page.runtimeType),
    title: '音匣',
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
  const _ConnectingPage({this.message, this.onCancel});

  final String? message;
  final VoidCallback? onCancel;

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const CircularProgressIndicator(),
            if (message != null) ...[
              const SizedBox(height: 16),
              Text(message!),
            ],
            if (onCancel != null) ...[
              const SizedBox(height: 12),
              TextButton(
                onPressed: onCancel,
                child: const Text('返回登录页'),
              ),
            ],
          ],
        ),
      ),
    );
  }
}
