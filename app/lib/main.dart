// 入口：把核心拉起来（§8.1 的数据目录 + logDir 两条规矩），然后交给
// ProviderScope + AppShell（§7）。核心起不来时不闪退，给一个说得清楚的
// 错误页（§7.4）——截图发回来就能定位。
//
// M1 的验收页已经退役：空状态搬进歌曲页（§7.4），app.info 搬进设置页的
// 「关于」。链路验收不变：起 App → 见空状态 → 设置页里 app.info 四个字段。
import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart' show SystemUiOverlayStyle;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:media_kit/media_kit.dart';
import 'package:path_provider/path_provider.dart';

import 'config/app_config.dart';
import 'config/app_config_store.dart';
import 'config/ios_rebase.dart';
import 'config/providers.dart';
import 'core/core_client.dart';
import 'core/ffi/core_client.dart';
import 'core/ffi/core_methods.dart';
import 'core/models/download.dart';
import 'features/discover/data/source_http_factory.dart';
import 'features/discover/data/throttled_http.dart';
import 'features/discover/providers.dart' show lyricsHttpProvider;
import 'features/downloads/data/download_repository.dart';
import 'features/downloads/providers.dart';
import 'features/downloads/saved_downloads.dart';
import 'features/library/data/library_repository.dart';
import 'features/library/providers.dart';
import 'features/settings/diagnostics.dart';
import 'features/sources/account_repository.dart';
import 'features/sources/credential_store.dart';
import 'features/sources/providers.dart';
import 'features/sources/remote_scanner.dart';
import 'features/sync/data/sync_repository.dart';
import 'platform/yx_platform.dart';
import 'ui/app_shell.dart';
import 'ui/shell/window_frame.dart' show CaptionStripGuard, RouteDepthObserver;
import 'ui/theme/theme.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  // §6.3：media_kit（libmpv）先于任何 Player 构造初始化。
  MediaKit.ensureInitialized();
  // 不用 final：两个分支（成功/失败）各赋值一次，分析器不允许 final 二次赋值。
  CoreClient? core;
  Object? startupError;
  // 下载启动配置（§6.5）的结果。失败不致命：本地库全功能不受影响，
  // 只是下载队列没被放行，下载页会看到任务一直排着。
  DownloadSettings? downloadSettings;
  // config.json（§8.2）。读坏了也不致命：默认值先跑，第一次写盘修回来。
  AppConfig? appConfig;
  AccountRepository? storageAccounts;
  String? startupDataDir;
  try {
    final dataDir = await defaultDataDir();
    startupDataDir = dataDir;
    // §7.4「崩溃」的 Dart 一半：装在核心初始化之前——核心起不起得来，
    // 未捕获错误都得先有地方落盘（<dataDir>\crash，§8.1）。用户可见的
    // 出口是设置页的「导出日志」。
    CrashLog('$dataDir${YxPlatform.pathSeparator}crash').install();
    final client = await FfiCoreClient.init(
      dataDir: dataDir,
      logDir: '$dataDir${YxPlatform.pathSeparator}logs',
    );
    try {
      appConfig = await loadAppConfig(dataDir);
    } on Object {
      // load 自己吞了坏文件；走到这里是更底层的意外。没有配置壳跑不起来
      // （appConfigProvider 必须注入），核心关掉再报错，别留个孤儿线程。
      await client.dispose();
      rethrow;
    }
    core = client;
    startupError = null;
  } on Object catch (e) {
    core = null;
    startupError = e;
    appConfig = null;
    // 启动失败只体现在错误页上，而错误页是给人看的：从命令行/CI 拉起来的
    // 进程 stderr 里什么都没有，冒烟测试就只能干瞪眼（2026-11-30 CI 上
    // 「进程活着但日志没写出」查了半天）。GUI 进程没人接管 stderr 时这句
    // 写到无效句柄上，无害。
    stderr.writeln('yinxia: 核心初始化失败：$e');
  }
  // 核心起来之后的几步各管各的：哪一步失败都不该把已经好好的核心判成
  // 「没起来」（那样错误页一挂，核心还泄漏着）。
  if (core != null && appConfig != null) {
    // iOS：重装后 App 容器换目录名，先把库里的绝对路径搬到新容器下（design.md
    // §20.5）。必须排在 download.configure 之前——那一步会把下载目录登记成
    // 库根，先登记的话这里就把它当成「撞上了」。失败不挡启动：下次启动再搬。
    if (YxPlatform.isIOS) {
      try {
        await _rebaseIosPaths(core, appConfig, startupDataDir!);
      } on Object catch (e) {
        debugPrint('启动：iOS 容器路径校正失败：$e');
      }
    }
    // 代理设置每次建连接时现读（FR-7.7），这里只要把配置对象交给它。
    final startupConfig = appConfig;
    final accounts = storageAccounts = AccountRepository.production(
        core, SecureCredentialStore(),
        proxySettings: () => startupConfig.proxySettings);
    try {
      // 必须在用户可能点下载之前把落盘目录交给核心（download.configure 的
      // 文档头）：核心在收到它之前不让队列跑。目录/并发度来自 config.json
      // （§8.2 download，缺省走平台默认 / 核心默认）；限速/UA 仍用核心默认。
      downloadSettings = await DownloadRepository(core).configure(
        DownloadSettings(
          dir: appConfig.downloadDir.isNotEmpty
              ? appConfig.downloadDir
              : await defaultDownloadDir(),
          concurrency: appConfig.downloadConcurrency,
        ),
      );
    } on Object catch (e) {
      // 不走 FlutterError.reportError：那会被 CrashLog 记成一次崩溃，下次
      // 启动弹「异常退出」。
      downloadSettings = null;
      debugPrint('启动：download.configure 失败：$e');
    }
    // §8.2 scanOnStart（缺省开）：库里已有根目录就开扫——App 关着期间
    // 外部动过文件的情况靠这一下追平（核心按 mtime 增量，很快）。空库
    // 不扫：首启引导（§7.4 的「添加音乐文件夹」）自己会带起第一次扫描。
    if (appConfig.scanOnStart) {
      unawaited(_scanOnStart(LibraryRepository(core), accounts,
          RemoteScanner(core, startupDataDir!)));
    }
    // design.md §6.7：配对过的设备每次扫描完成后重试一遍同步的挂起队列——
    // 别的设备收藏的歌这时才刚进本机库。不挡启动，失败只记一行。启动 / 定时
    // 同步不在这里：那是 SyncScheduler（features/sync），由壳 watch 着活到退出。
    if (appConfig.syncToken.isNotEmpty) {
      final syncRepo = SyncRepository(core);
      unawaited(LibraryRepository(core).scanDone.forEach((_) async {
        try {
          await syncRepo.retryPending();
        } on Object {
          // 下次扫描 / 下次同步再试。
        }
      }));
    }
  }
  // 闭包里保不住 appConfig 的非空提升，先抓一份。
  final AppConfig? configOrNull = appConfig;
  final accountsOrNull = storageAccounts;
  // 在线歌词（design.md §6.2「在线歌词」）的 HTTP 出口：每家歌词接口各一道
  // 限速闸，共用一个连接池。App 活多久它活多久，不用关。超时比曲源短
  // （默认 15 秒）：歌词就几 KB，某家接口在当前网络下连不通（比如人在国外、
  // QQ 音乐不通）时，拖满 15 秒才换下一家太久了。
  final lyricsIo = createSourceHttpClient(timeout: const Duration(seconds: 8));
  runApp(ProviderScope(
    overrides: [
      for (final id in AppConfig.knownLyricsProviders)
        lyricsHttpProvider(id)
            .overrideWithValue(ThrottledSourceHttpClient(lyricsIo)),
      // 核心没起来时干脆不 override：错误页不会碰任何 provider，
      // 真碰到了 coreClientProvider 自己会给出「谁忘了注入」的说明。
      if (core != null) coreClientProvider.overrideWithValue(core),
      if (accountsOrNull != null)
        accountRepositoryProvider.overrideWith((ref) {
          ref.onDispose(accountsOrNull.close);
          return accountsOrNull;
        }),
      // 实际生效的那一份（并发度可能被核心夹断）：设置页读它刷新控件。
      // FutureProvider 没有 overrideWithValue，用 overrideWith 返回已备好
      // 的值——和 overrideWithValue 等价，configure 已经在启动期跑完了。
      if (downloadSettings != null)
        // 闭包捕获不做 null 提升，外面的 if 它看不见，得自己补 !。
        downloadSettingsProvider.overrideWith((ref) async => downloadSettings!),
      if (appConfig != null) appConfigProvider.overrideWithValue(appConfig),
      // 主题模式从 config 起步（§8.2 theme），之后由设置页改 StateProvider。
      if (configOrNull != null)
        themeModeProvider.overrideWith((_) => configOrNull.theme),
    ],
    child: YinxiaApp(startupError: startupError),
  ));
}

/// iOS 启动期的路径校正（design.md §20.5）：比对这次和上次的 App 容器，换了就把
/// 核心库、唱盘页下载的账本、配置里的绝对路径搬过去。比对和决定的逻辑在
/// config/ios_rebase.dart（那里不碰 FFI，用例在 Windows 上跑）；这里只把两个
/// 搬运动作接到核心和账本上。
Future<void> _rebaseIosPaths(
    CoreClient core, AppConfig config, String dataDir) async {
  final moved = await rebaseIosPaths(
    config: config,
    dataDir: dataDir,
    documentsDir: (await getApplicationDocumentsDirectory()).path,
    rebaseCore: (from, to) =>
        core.call(CoreMethods.libraryRebasePaths, {'from': from, 'to': to}),
    rebaseLedger: (from, to) => SavedDownloadStore(() async =>
            File('$dataDir${YxPlatform.pathSeparator}saved-downloads.json'))
        .rebasePaths(from, to),
  );
  if (moved) debugPrint('启动：iOS 的 App 容器换了，库里的路径已经搬到新容器下。');
}

Future<void> _scanOnStart(LibraryRepository library, AccountRepository accounts,
    RemoteScanner scanner) async {
  try {
    final roots = await library.roots();
    if (roots.any((root) => !root.isRemote && root.enabled)) {
      // 订阅先于 start，极小的文件夹也来得及接收完成事件。
      final finished = Completer<void>();
      String? scanId;
      final early = <Object?>{};
      final subscription = library.scanDone.listen((event) {
        if (scanId == null) {
          early.add(event['scanId']);
        } else if (event['scanId'] == scanId && !finished.isCompleted) {
          finished.complete();
        }
      });
      try {
        scanId = await library.startScan();
        if (!early.contains(scanId)) {
          await finished.future.timeout(const Duration(hours: 1));
        }
      } finally {
        await subscription.cancel();
      }
    }
    final cutoff = DateTime.now()
        .subtract(const Duration(hours: 6))
        .millisecondsSinceEpoch;
    for (final root in roots) {
      final account = root.accountId;
      if (!root.isRemote ||
          !root.enabled ||
          root.state != 'ready' ||
          account == null ||
          root.lastScanAt >= cutoff) {
        continue;
      }
      try {
        await scanner.scan(root, await accounts.providerFor(account));
      } on Object catch (error) {
        debugPrint('启动：远程扫描失败：$error');
      }
    }
  } on Object catch (error) {
    debugPrint('启动：scanOnStart 失败：$error');
  }
}

/// §6.5 的下载落盘目录：`Music\Yinxia`。Windows 上挂在用户主目录的
/// 音乐文件夹下（和资源管理器里的「音乐」同一个位置）；iOS 放在 Documents
/// 下（design.md §20.2）——开了 UIFileSharingEnabled，Documents 在「文件」App
/// 的「我的 iPhone → 音匣」里看得见，下载的歌从那里就能拿走；别的平台没有
/// 这么现成的公共目录约定（Android 的公共 Music 得走 MediaStore，§18），
/// 先落在应用支持目录里。这个目录不在任何音乐目录之下时（手机上一定
/// 如此），核心会自己把它登记成音乐目录——下载的歌才进得了曲库（FR-3.1，
/// design.md §18.8 落地注）。
Future<String> defaultDownloadDir() async {
  if (YxPlatform.isWindows) {
    final home = YxPlatform.environment['USERPROFILE'];
    if (home != null && home.isNotEmpty) return '$home\\Music\\Yinxia';
    return 'Music\\Yinxia';
  }
  if (YxPlatform.isIOS) {
    final documents = await getApplicationDocumentsDirectory();
    return '${documents.path}/Music/Yinxia';
  }
  final support = await getApplicationSupportDirectory();
  return '${support.path}${YxPlatform.pathSeparator}Music'
      '${YxPlatform.pathSeparator}Yinxia';
}

/// §8.1 的数据目录。目录本身不用提前建——核心那边 `createDirs` 会建。
Future<String> defaultDataDir() async {
  if (YxPlatform.isWindows) {
    final appData = YxPlatform.environment['APPDATA'];
    if (appData != null && appData.isNotEmpty) {
      return '$appData\\Yinxia';
    }
    // 正常情况下 Windows 总有 APPDATA；真没有（比如某些精简的嵌入式壳），
    // 用当前目录下的 .yinxia 兜底，别把启动搞挂。
    return '.yinxia';
  }
  // Android：/data/user/0/com.yinxia.app/files（就是 §8.1 写的
  // /data/data/... 的多用户别名）；iOS：<App 容器>/Library/Application Support
  // （容器名每次重装都变，见上面的 _rebaseIosPaths）；macOS：
  // ~/Library/Application Support/<…>。
  // 用 path_provider 而不是拼 /data/data 的字面量：工作资料夹（user 0 之外）
  // 里那个字面量是错的。
  return (await getApplicationSupportDirectory()).path;
}

class YinxiaApp extends ConsumerWidget {
  const YinxiaApp({super.key, this.startupError});

  /// main 里那次 `CoreClient.init` 失败的原因。null = 一切正常。
  final Object? startupError;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    // 深浅两套都给，跟 themeMode 走（§8.2 theme，设置页「外观」切换时这里重建）。
    final mode = ref.watch(themeModeProvider);
    return MaterialApp(
      title: '音匣',
      theme: buildYxLightTheme(),
      darkTheme: buildYxDarkTheme(),
      // 顶栏那一条：上面盖着别的页面时整条让给那一页（design.md §7.1 落地注）。
      navigatorObservers: [RouteDepthObserver(ref)],
      builder: (context, child) => CaptionStripGuard(
        // 手机上的状态栏（时钟 / 电量）跟着主题走（design.md §7.3 落地注
        // 「缺省浅色」）。壳的顶部没有 AppBar，没人替它告诉系统图标该是深
        // 还是浅——浅色界面配系统缺省的白色图标就看不见了。带 AppBar 的
        // 页面自己那一层盖在它上面，优先。
        child: AnnotatedRegion<SystemUiOverlayStyle>(
          value: _statusBarStyle(context),
          child: child!,
        ),
      ),
      themeMode: switch (mode) {
        AppThemeMode.dark => ThemeMode.dark,
        AppThemeMode.light => ThemeMode.light,
        AppThemeMode.system => ThemeMode.system,
      },
      home: startupError == null
          ? const AppShell()
          : _StartupErrorView(error: startupError!),
    );
  }
}

/// 整个 App 兜底的状态栏样式：底色取主题的窗口底色，图标的明暗跟主题
/// （Android 看 `statusBarIconBrightness`，iOS 看 `statusBarBrightness`，
/// 两边的意思正好相反）。只动状态栏，导航栏保持系统的样子。Android 15 起
/// 底色不再生效（状态栏透明，由 App 画到它底下），图标的明暗仍然管用；
/// 桌面端没有状态栏，这一层不起作用。
SystemUiOverlayStyle _statusBarStyle(BuildContext context) {
  final dark = Theme.of(context).brightness == Brightness.dark;
  return SystemUiOverlayStyle(
    statusBarColor: YxColors.of(context).background,
    statusBarIconBrightness: dark ? Brightness.light : Brightness.dark,
    statusBarBrightness: dark ? Brightness.dark : Brightness.light,
  );
}

/// 启动期失败的展示。库找不到 / ABI 对不上这类错误用户看不懂，但把原始
/// 错误带出去（截图发回来）有用；重试需要重启进程，界面给不了。
class _StartupErrorView extends StatelessWidget {
  const _StartupErrorView({required this.error});

  final Object error;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Scaffold(
      appBar: AppBar(title: const Text('音匣')),
      body: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 520),
          child: Card(
            color: theme.colorScheme.errorContainer,
            child: Padding(
              padding: const EdgeInsets.all(24),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(Icons.error_outline,
                      size: 48, color: theme.colorScheme.error),
                  const SizedBox(height: 16),
                  Text('核心没起来', style: theme.textTheme.titleMedium),
                  const SizedBox(height: 8),
                  Text('$error', style: theme.textTheme.bodySmall),
                  const SizedBox(height: 16),
                  Text(
                    '重启 App 会再试一次；持续失败的话把这个错误截图发回来。',
                    style: theme.textTheme.bodySmall
                        ?.copyWith(color: theme.colorScheme.onSurfaceVariant),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}
