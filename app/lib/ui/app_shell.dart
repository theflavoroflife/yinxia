// §7.1 的布局骨架。桌面（≥900px，2026-12-02 按网易云的路数重排，见
// shell/sidebar.dart、shell/top_bar.dart）：左边一条 200px 的分组文字导航
// （歌单直接列在里面），右边自上而下是顶栏（搜索 / 主题 / 设置）、内容、
// 播放栏。专辑 / 艺术家 / 文件夹收进了「音乐库」的页内标签。
// 移动端（<900px）是底部 3 Tab：发现 / 音乐库 / 我的。「音乐库」Tab 是
// 标题 + 曲目数 + 一排页内标签（歌曲/专辑/艺术家，和桌面同一种标签；
// 文件夹是桌面浏览方式，§7.2，窄屏不进）；「我的」
// 是一行图标入口（我喜欢的/最近播放/下载/设置）加歌单列表
// （playlist/mine_page.dart，2026-12-10 按网易云手机端重排），四个入口推成
// 带 AppBar 的二级页——内容页都是壳的内嵌分区，路由这层补 Scaffold。二级页
// 推在内容区自己的 Navigator 上（2026-12-10，§7.1 落地注「手机的二级页」）：
// 只盖住内容区，迷你播放栏留在底下，底部 Tab 让位。
// 歌单列表在手机上只在这个 Tab 里：原来的「播放列表」Tab 列的是
// 同一批，2026-12-10 用户同意并掉（§13.1）；「播放列表」总览页只剩桌面侧栏在用。
// 扫描进度（§7.4，ScanProgressStrip）宽屏在侧边栏底部，窄屏在内容区最上面。
//
// 网页（design.md §23.4，2026-12-14）：同一套壳编成 WASM。发现 / 文件夹 /
// 下载三页只有原生上有，列在 shell/pages.dart 的 kHiddenSections 里，侧栏、
// 底部 Tab、「我的」的入口都据它不出——网页的底部 Tab 只剩「音乐库」「我的」；
// 设置页网页上有一份小的（外观、解除配对、关于），入口照常出。壳自己只剩
// 纯 Dart 的部分：退进程、崩溃提示经 shell/shell_native.dart，「添加音乐
// 文件夹」经 common/add_music_folder.dart，都是开关文件。
//
// 播放栏（§7.1 / M3）挂在 Scaffold 的 bottomNavigationBar 位置（窄屏常驻
// MiniPlayer，压在底部 Tab 上）；宽屏在内容列末端。点播放栏的封面/标题进
// 全屏播放页（PlayerPage）。
//
// 播放栏的 SnackBar 提示（「无法播放 X，已跳到下一首」）在这层订阅
// service.notices：壳是唯一常驻的 widget，提示不会跟着分区切换丢。
import 'dart:async';
import 'dart:ui' show AppExitResponse;

import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:yinxia/l10n/yx_l10n.dart';

import '../config/app_config.dart' show SyncMode;
import '../config/providers.dart';
import '../core/models/track.dart';
import '../features/library/providers.dart'
    show
        coreClientProvider,
        folderWatcherProvider,
        libraryRepositoryProvider,
        libraryRootsProvider,
        libraryStatsProvider,
        trackQueryProvider;
import '../features/playlist/providers.dart'
    show
        favoriteIdsProvider,
        favoriteTracksProvider,
        playlistRepositoryProvider,
        playlistsProvider;
import '../features/relay/relay_controller.dart'
    show RelayController, RelayNotice;
import '../features/relay/relay_controller_provider.dart'
    show relayControllerProvider;
import '../features/settings/providers.dart' show appInfoProvider;
import '../features/sources/remote_scan_scheduler_provider.dart'
    show remoteScanSchedulerProvider;
import '../features/sync/sync_scheduler_provider.dart'
    show syncSchedulerProvider;
import '../features/sync/sync_trigger_provider.dart' show syncTriggerProvider;
import '../features/webservice/web_access.dart'
    show startWebAccessOnLaunch, stopWebAccessOnQuit;
import '../platform/desktop_host.dart';
import '../platform/yx_platform.dart';
import '../playback/floating_lyrics.dart' show floatingLyricsControllerProvider;
import '../platform/media_controls.dart';
import '../platform/tray_controller.dart';
import '../playback/player_providers.dart';
import 'common/add_music_folder.dart';
import 'common/search_focus.dart';
import 'common/track_selection.dart' show trackSelectionProvider;
import 'common/views.dart' show ScanProgressStrip;
import 'library/albums_page.dart';
import 'library/artists_page.dart';
import 'library/songs_page.dart';
import 'playback/player_bar.dart';
import 'playlist/favorites_page.dart';
import 'playlist/mine_page.dart';
import 'playlist/playlist_detail_page.dart';
import 'playlist/playlists_page.dart';
import 'playlist/recent_page.dart';
import 'shell/pages.dart';
import 'shell/section.dart';
import 'shell/shell_native.dart';
import 'shell/sidebar.dart';
import 'shell/top_bar.dart';
import 'shell/window_frame.dart';
import 'theme/theme.dart';
import 'web/web_cloud_controls.dart';

export 'shell/section.dart' show YxSection;

class AppShell extends ConsumerStatefulWidget {
  const AppShell({super.key});

  @override
  ConsumerState<AppShell> createState() => _AppShellState();
}

class _AppShellState extends ConsumerState<AppShell> {
  YxSection _section = YxSection.songs;
  String? _desktopPlaylistId;

  /// 窄屏底部 Tab（§7.1）：发现 / 音乐库 / 我的。
  /// 默认打开音乐库（和桌面落在歌曲页一致）。
  _MobileTab _mobileTab = _MobileTab.library;

  /// 「音乐库」里的子分区（歌曲 / 专辑 / 艺术家 / 文件夹）：窄屏是「音乐库」
  /// Tab 里的页内标签（2026-12-10 起和桌面同一种标签，§7.3 落地注「窄屏的
  /// 音乐库」），宽屏是「音乐库」页内的标签。宽窄共用一个状态。
  YxSection _librarySub = YxSection.songs;
  YxSection _discoverSub = YxSection.onlineSearch;

  /// 窄屏内容区自己的 Navigator（§7.1 落地注「手机的二级页」）。根是三个
  /// Tab 的内容页，从内容页推进去的二级页（歌单 / 专辑 / 艺术家详情、「我的」
  /// 的四个入口）只盖住内容区——迷你播放栏留在底下。壳的 context 在它外
  /// 面，壳自己推二级页（[_pushSection]）要走这个 key。
  final _mobileNavKey = GlobalKey<NavigatorState>();

  /// 上面那个 Navigator 的观察者：数着压了几页二级页，并把它记进全局的
  /// routeDepthProvider（自绘标题栏那一条要让出来给二级页的 AppBar 点，
  /// window_frame.dart 的 CaptionStripGuard 只看这个数）。在 initState 里建。
  late final _MobileNavObserver _mobileNav;

  /// 给 Navigator 的 observers。按列表本身认（换一个列表等于换了一套观察
  /// 者），所以要一直用同一个实例。
  late final List<NavigatorObserver> _mobileNavObservers;

  /// 内容区上压着几页二级页：>0 时底部 Tab 让位。
  final _mobileSubPages = ValueNotifier<int>(0);

  /// 宽屏顶栏的搜索框（搜音乐库）。窄屏没有顶栏，搜索框在歌曲页里。
  final _search = TextEditingController();
  Timer? _searchDebounce;

  StreamSubscription<String>? _noticesSub;

  /// 接力的提示（features/relay）。网盘投递箱模式之外是空的。
  StreamSubscription<RelayNotice>? _relaySub;

  /// 定时关闭 / 无操作自动暂停的提示。
  StreamSubscription<String>? _sleepSub;

  /// 关窗（标题栏 ×、Alt+F4、任务栏关闭）走引擎的 requestAppExit，在这里
  /// 接住，和 Ctrl+Q 走同一套收尾（[_shutdown]）。
  late final AppLifecycleListener _lifecycle;

  /// 收尾只做一次：Ctrl+Q 和关窗可能前后脚到。
  Future<void>? _shutdownFuture;

  /// §7.6 托盘：图标 + 菜单 + 关窗判定。没有原生端（测试、非 Windows）
  /// 时 [DesktopHost.supported] 为 false，一切都退化成空操作。
  late final TrayController _tray;

  /// §7.7 系统媒体控制（媒体键 + 系统媒体浮窗）。同样随 supported 退化。
  late final MediaControlsController _media;

  /// 自绘标题栏（§7.1 落地注，Windows）：顶栏上哪些地方要留给自己点。
  late final CaptionRegions _caption;
  StreamSubscription<bool>? _maximizedSub;

  final _keyAction = _TypingAwareAction();

  @override
  void initState() {
    super.initState();
    _mobileNav = _MobileNavObserver(
      depth: ref.read(routeDepthProvider.notifier),
      onStacked: (count) => _mobileSubPages.value = count,
    );
    _mobileNavObservers = [_mobileNav];
    _lifecycle = AppLifecycleListener(
      onExitRequested: () async {
        // §7.6：关窗 ≠ 退出。托盘接住就取消退出，播放不断。
        if (await _tray.hideToTray(ref.read(appConfigProvider))) {
          return AppExitResponse.cancel;
        }
        await _shutdown();
        return AppExitResponse.exit;
      },
      // 回前台同步：服务器模式立刻同步；网盘投递箱模式按自动同步周期节流（例如默认每天
      // 一次，距上次同步未满一天时不重复拉网盘，超过一天再切回来就自动同步一轮）。
      onResume: () {
        final config = ref.read(appConfigProvider);
        if (!config.syncAutoSync) return;
        if (config.syncMode == SyncMode.mailbox && config.syncLastSyncAt > 0) {
          final elapsedMs =
              DateTime.now().millisecondsSinceEpoch - config.syncLastSyncAt;
          final intervalMs = config.syncAutoSyncMinutes * 60 * 1000;
          if (elapsedMs >= 0 && elapsedMs < intervalMs) return;
        }
        ref.read(syncTriggerProvider).kick();
      },
    );
    // 网页访问（design.md §23.5）：配置里开着就在核心起来之后监听，退出时在
    // _shutdown 里收掉。关着（缺省）时这一句什么都不做。
    startWebAccessOnLaunch(ref);
    // 播放栏的提示（§6.3 解码失败等）→ SnackBar。壳常驻，订阅不丢。
    _noticesSub = ref.read(playerServiceProvider).notices.listen((message) {
      // 事件可能在 shell 拆到一半时才到（dispose 竞态），mounted 先判。
      if (!mounted) return;
      ScaffoldMessenger.maybeOf(context)
        ?..hideCurrentSnackBar()
        ..showSnackBar(SnackBar(content: Text(message)));
    });
    _sleepSub = ref.read(sleepTimerProvider).notices.listen((message) {
      if (!mounted) return;
      ScaffoldMessenger.maybeOf(context)
          ?.showSnackBar(SnackBar(content: Text(message)));
    });
    // 跨设备播放接力的提示（「手机正在播放 X……」，design.md §21.4）：和上面同一个
    // 地方。接力的控制器跟着同步引擎重建（切同步模式、改同步位置），所以用
    // listenManual 而不是 read 之后订一次：换了一个控制器，订阅跟着换过去。
    // 只在网盘投递箱模式下有（别的模式下 relayControllerProvider 为空）。
    ref.listenManual<RelayController?>(relayControllerProvider,
        (previous, next) {
      if (identical(previous, next)) return;
      unawaited(_relaySub?.cancel());
      _relaySub = null;
      _relaySub = next?.notices.listen((notice) {
        if (!mounted) return;
        ScaffoldMessenger.maybeOf(context)
          ?..hideCurrentSnackBar()
          ..showSnackBar(SnackBar(
            content: Text(notice.message),
            duration: const Duration(seconds: 5),
            showCloseIcon: true,
            action: notice.canTakeover
                // 按下去的时候再取一次控制器：提示挂着的那几秒里它可能已经换了。
                ? SnackBarAction(
                    label: context.tr('接力'),
                    onPressed: () => ref
                        .read(relayControllerProvider)
                        ?.takeover(notice.deviceId),
                  )
                : null,
          ));
      });
    }, fireImmediately: true);
    // §7.6 托盘：图标 + 右键菜单 + 关窗判定。没有原生端（测试、非 Windows）
    // 时 DesktopHost.supported 为 false，一切都退化成空操作。
    _tray = TrayController(
      host: ref.read(desktopHostProvider),
      player: ref.read(playerServiceProvider),
      onQuit: _quit,
    );
    unawaited(_tray.start());
    // §7.7：封面取 320 档（浮窗缩略图用不着原图），按曲目查——同专辑借
    // 封面的规则核心那边做（§6.2）。
    // 同时直连 lookupTrack / lookupFavorite / setFavorite：锁屏或后台自动
    // 切歌时，MediaControlsController 直接响应 player.currentId 变化，不再
    // 依赖 Flutter UI 帧驱动的 nowPlayingProvider。
    _media = MediaControlsController(
      host: ref.read(desktopHostProvider),
      player: ref.read(playerServiceProvider),
      coverPath: (track) =>
          ref.read(libraryRepositoryProvider).coverPath(track.id, px: 320),
      lookupTrack: (id) => ref.read(libraryRepositoryProvider).getTrack(id),
      lookupFavorite: (id) async {
        final ids = ref.read(favoriteIdsProvider).valueOrNull;
        if (ids != null) return ids.contains(id);
        final page =
            await ref.read(playlistRepositoryProvider).favorites(limit: 500);
        return page.items.any((f) => f.trackId == id);
      },
      setFavorite: (id, value) async {
        final actual =
            await ref.read(playlistRepositoryProvider).setFavorite(id, value);
        ref.invalidate(favoriteIdsProvider);
        ref.invalidate(favoriteTracksProvider);
        return actual;
      },
      // FR-5.6：拔耳机暂停，设置页「播放」卡可关。
      pauseOnDeviceChange: () =>
          ref.read(appConfigProvider).playbackPauseOnUnplug,
    );
    unawaited(_media.start());
    // 自绘标题栏（§7.1 落地注）：原生那边一开始是关的（系统标题栏），这里按
    // 设置打开；没有原生端的平台 / 用例里得到 false，界面照常带系统标题栏。
    // 顶栏上要留给自己点的区域登记在全 App 共用的一份里（captionRegionsProvider）。
    final host = ref.read(desktopHostProvider);
    _caption = ref.read(captionRegionsProvider);
    unawaited(_syncWindowFrame());
    _maximizedSub = host.windowMaximized.listen((maximized) {
      if (mounted) ref.read(windowMaximizedProvider.notifier).state = maximized;
    });
    // 托盘提示 / 系统媒体浮窗跟着换曲走（nowPlaying 只在 currentId 变时
    // 重查，见 player_providers.dart 的 select）。核心没起来时是 error 态，
    // 跳过。fireImmediately：壳建起来之前就已恢复好的那首（§8.2
    // lastSession）也得挂上。
    ref.listenManual<AsyncValue<Track?>>(
      nowPlayingProvider,
      (previous, next) => next.maybeWhen(
          data: (track) {
            unawaited(_tray.setNowPlaying(track));
            unawaited(_media.setNowPlaying(track));
          },
          orElse: () {}),
      fireImmediately: true,
    );
    // App 内收藏变动时同步给锁屏媒体卡片（星星 / 红心激活态）。
    ref.listenManual<AsyncValue<Set<String>>>(
      favoriteIdsProvider,
      (previous, next) => next.maybeWhen(
        data: (ids) => _media.syncFavoriteIds(ids),
        orElse: () {},
      ),
    );
    // §7.4「提示导出日志」的启动检测：上次会话留了崩溃记录 → 引导导出。
    // listenManual 而不是 read(.future)：appInfoProvider 是 autoDispose，
    // 没人监听的话算完就拆，future 可能等不到结果。有没有崩溃记录、怎么弹
    // 在 shell_native.dart（只有原生那一支有；核心没起来时 app.info 失败，
    // 静默跳过——设置页的日志卡还在）。
    ref.listenManual<AsyncValue<Map<String, dynamic>>>(
      appInfoProvider,
      (previous, next) {
        next.maybeWhen(
            data: (info) => maybeShowCrashPrompt(context, info), orElse: () {});
      },
    );
  }

  @override
  void dispose() {
    _lifecycle.dispose();
    unawaited(_noticesSub?.cancel());
    unawaited(_sleepSub?.cancel());
    unawaited(_relaySub?.cancel());
    unawaited(_tray.dispose());
    unawaited(_media.dispose());
    unawaited(_maximizedSub?.cancel());
    _searchDebounce?.cancel();
    _search.dispose();
    // 内容区 Navigator 拆的时候不会逐页通知观察者：还压着的二级页在这里
    // 一次退掉，不然 routeDepthProvider 多出来的数没人还。
    _mobileNav.release();
    _mobileSubPages.dispose();
    super.dispose();
  }

  /// 自绘标题栏：按设置问原生开 / 关，结果写进 [windowFrameProvider]。没生效
  /// 时把登记过的「留给自己点」的区域清掉。
  Future<void> _syncWindowFrame() async {
    final on = await syncWindowFrame(ref);
    if (!mounted) return;
    ref.read(windowFrameProvider.notifier).state = on;
    if (!on) _caption.clear();
  }

  /// 侧栏点了某一项。「音乐库」记住上次的子标签，别的分区照切。曲目行
  /// 的选中只属于刚才那一页，换页清掉（§7.2 落地注「键盘和多选」）。
  void _select(YxSection s) => setState(() {
        _section = s;
        _desktopPlaylistId = null;
        if (kLocalTabs.contains(s)) _librarySub = s;
        ref.read(trackSelectionProvider.notifier).clear();
      });

  void _selectPlaylist(String id) => setState(() {
        _section = YxSection.playlists;
        _desktopPlaylistId = id;
        ref.read(trackSelectionProvider.notifier).clear();
      });

  /// 「音乐库」里换子标签（宽屏页内标签、窄屏 Tab 里的标签共用）。换页
  /// 就把曲目行的选中清掉，和 [_select] 同一待遇。
  void _selectLibrarySub(YxSection s) => setState(() {
        _librarySub = s;
        ref.read(trackSelectionProvider.notifier).clear();
      });

  /// 顶栏搜索框的文字变了：人不在音乐库就先切过去（搜索是搜音乐库的，
  /// 留在别的页面上看不到结果），查询本身防抖 300ms（和歌曲页窄屏同款）。
  void _onSearchChanged(String value) {
    if (_section != YxSection.songs || _librarySub != YxSection.songs) {
      _select(YxSection.songs);
    }
    _searchDebounce?.cancel();
    _searchDebounce = Timer(const Duration(milliseconds: 300), () {
      ref.read(trackQueryProvider.notifier).setSearch(value);
    });
  }

  Widget _page(YxSection s) => switch (s) {
        YxSection.discover => const DiscoverPage(),
        YxSection.songs => const SongsPage(),
        YxSection.onlineSearch => const AggregatorSearchPage(embedded: true),
        YxSection.albums => const AlbumsPage(),
        YxSection.artists => const ArtistsPage(),
        YxSection.folders => const FoldersPage(),
        YxSection.favorites => const FavoritesPage(),
        YxSection.recent => const RecentPage(),
        YxSection.playlists => const PlaylistsPage(),
        YxSection.downloads => const DownloadsPage(),
        YxSection.settings => const SettingsPage(),
      };

  @override
  Widget build(BuildContext context) {
    final wide = MediaQuery.of(context).size.width >= 900;
    // 定时同步（§6.7 补遗）要活到 App 退出：非 autoDispose 的 provider 读一次
    // 就常驻，壳是天然的宿主。配对了才建得出来，没配对是 null。
    ref.watch(syncSchedulerProvider);
    // 远程音乐源定期增量扫描（Google Drive / WebDAV / 百度网盘新增歌曲自动入库）：
    // 非 autoDispose，壳读一次活到退出。
    ref.watch(remoteScanSchedulerProvider);
    // 监视文件夹（§13.1）同理：非 autoDispose，壳读一次活到退出。
    ref.watch(folderWatcherProvider);
    // 桌面悬浮歌词（§7.8）同理：控制器不挂在 widget 树上，壳读一次让它活到退出。
    ref.watch(floatingLyricsControllerProvider);
    // 跨设备播放接力（§21.4）同理：要一直听播放器、每轮同步之后重读各设备的状态。
    ref.watch(relayControllerProvider);
    if (wide) {
      // 窄屏的内容区 Navigator 跟着窄屏布局一起拆了，拆的时候不会逐页通知
      // （[_MobileNavObserver.release] 的注）：还压着二级页就把层数退回去。
      // build 里不能改 provider（Riverpod 不让），下一帧再退。
      if (_mobileNav.stacked > 0) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted) _mobileNav.release();
        });
      }
      return _withShortcuts(Scaffold(
        body: Row(
          children: [
            YxSidebar(
              section: _section,
              onSelect: _select,
              selectedPlaylistId: _desktopPlaylistId,
              onSelectPlaylist: _selectPlaylist,
            ),
            const VerticalDivider(width: 1),
            Expanded(
              child: Column(
                children: [
                  YxTopBar(
                    searchController: _search,
                    onSearchChanged: _onSearchChanged,
                    // 这个平台上没有设置页时不给回调，顶栏就不出按钮。
                    onSettings: kHiddenSections.contains(YxSection.settings)
                        ? null
                        : () => _select(YxSection.settings),
                    captionRegions: _caption,
                  ),
                  Expanded(child: _desktopPage()),
                  const PlayerBar(),
                ],
              ),
            ),
          ],
        ),
      ));
    }

    // 移动端（<900px，§7.1）：底部 3 Tab，内容见 _mobileBody()。
    // 窄屏（§7.1）：播放栏（MiniPlayer）压在底部 Tab 上面。
    return _withShortcuts(Scaffold(
      // 手机上内容从状态栏下面开始（不然标题压在时间/信号上）；底部由
      // PlayerBar / NavigationBar 自己处理手势条。
      body: SafeArea(
        bottom: false,
        // 扫描进度（§7.4）：宽屏挂在侧边栏底部，窄屏没有侧边栏，放在内容区
        // 最上面——三个 Tab 都看得见，和宽屏一样不挑分区。没在扫时不占地方。
        child: Column(
          children: [
            const ScanProgressStrip(),
            Expanded(
              // 内容区自己带一层 Navigator（§7.1 落地注「手机的二级页」）：
              // 从内容页推进去的二级页只盖住内容区，迷你播放栏留在底下。
              // 系统返回键交给 NavigatorPopHandler：内容区上压着二级页时它
              // 先退二级页（两边的回调都要自己判条件，见 [_withShortcuts]）。
              child: NavigatorPopHandler<Object?>(
                onPopWithResult: (result) =>
                    _mobileNavKey.currentState?.maybePop(result),
                // 壳的 Scaffold 已经按键盘缩过一次、状态栏和手势条由外面
                // 的 SafeArea / 播放栏管：二级页自己的 Scaffold 不再扣第二遍。
                // 必须从 SafeArea 里面的 context 取 MediaQuery（所以要这层
                // Builder）：拿壳自己的 context 取到的是 SafeArea 之前的那份，
                // 状态栏留白还在，二级页的 AppBar 会再让一遍——标题底下多出
                // 一条空白（有状态栏留白才看得出来，用例里要专门给）。
                child: Builder(
                  builder: (context) => MediaQuery.removeViewInsets(
                    context: context,
                    removeBottom: true,
                    child: MediaQuery.removePadding(
                      context: context,
                      removeBottom: true,
                      child: Navigator(
                        key: _mobileNavKey,
                        observers: _mobileNavObservers,
                        // 根就是三个 Tab 的内容页本身；壳 setState 时 Navigator
                        // 会让它重画（换 Tab、换子分区）。
                        onGenerateRoute: (_) => MaterialPageRoute<void>(
                          builder: (_) => _mobileBody(),
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
      bottomNavigationBar: ValueListenableBuilder<int>(
        valueListenable: _mobileSubPages,
        builder: (context, count, _) => Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (count > 0)
              Material(
                color: YxColors.of(context).card,
                child: const SafeArea(top: false, child: PlayerBar()),
              )
            else ...[
              const PlayerBar(),
              _mobileNavBar(),
            ],
          ],
        ),
      ),
    ));
  }

  /// 宽屏的内容区：「音乐库」带页内标签；「我喜欢的」「最近播放」页面
  /// 自带头部（track_table.dart 的 TrackListHeader，上面有「播放全部」）；
  /// 其余是标题 + 内容。
  Widget _desktopPage() {
    if (kLocalTabs.contains(_section)) return _localPage();
    if (_section == YxSection.playlists) {
      if (_desktopPlaylistId != null) {
        final playlist = ref
            .watch(playlistsProvider)
            .valueOrNull
            ?.where((playlist) => playlist.id == _desktopPlaylistId)
            .firstOrNull;
        if (playlist != null) {
          return PlaylistDetailPage(
            key: ValueKey(playlist.id),
            playlist: playlist,
            onBack: () => _select(YxSection.playlists),
            // 仅本机改回同步会换歌单 id（§19.11）：壳里跟着换。
            onReplaced: (newId) => setState(() => _desktopPlaylistId = newId),
          );
        }
      }
      return _titled(
        _section,
        page: PlaylistsPage(onOpenPlaylist: _selectPlaylist),
      );
    }
    if (_section == YxSection.settings) {
      return const SettingsPage(showHeading: true);
    }
    if (_section == YxSection.favorites || _section == YxSection.recent) {
      return _page(_section);
    }
    return _titled(_section);
  }

  /// 音乐库标题后面的曲目数：与右上角来源筛选下拉菜单当前选中项的数字完全一致
  /// （选「全部」显示全部目录之和，选「排除群晖」/ 某来源显示对应合计；若正在
  /// 搜索则显示搜索命中数）。
  int? _libraryTrackCount() {
    if (_librarySub == YxSection.songs) {
      final query = ref.watch(trackQueryProvider.select((s) => (
            sourceKind: s.filter.sourceKind,
            search: s.filter.search,
            total: s.total,
          )));
      if (query.search != null && query.search!.isNotEmpty) {
        return query.total;
      }
      final roots = ref.watch(libraryRootsProvider).valueOrNull;
      if (roots != null) {
        return sourceFilterTrackCount(roots, query.sourceKind);
      }
    }
    return ref.watch(libraryStatsProvider).valueOrNull?.tracks;
  }

  /// 宽屏的「音乐库」：标题 + 曲目数 + 页内标签（歌曲 / 专辑 / 艺术家 /
  /// 文件夹），下面是当前标签那一页。网易云的本地音乐页就是这个结构。
  Widget _localPage() {
    final theme = Theme.of(context);
    final colors = YxColors.of(context);
    final trackCount = _libraryTrackCount();
    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(28, 10, 20, 0),
          child: Row(
            children: [
              Text(sectionTitle(context, YxSection.songs),
                  style: theme.textTheme.titleLarge),
              const SizedBox(width: 12),
              Text(
                trackCount == null
                    ? ''
                    : context.tr('{count} 首', {'count': trackCount}),
                style: theme.textTheme.bodyMedium
                    ?.copyWith(color: colors.textSecondary),
              ),
              if (_librarySub == YxSection.songs) ...[
                const SizedBox(width: 12),
                const DailyRandomToggleButton(),
                const SizedBox(width: 8),
                const SourceFilterDropdown(),
              ],
              const Spacer(),
              // 网页上没有「文件夹」标签（design.md §23.4）。
              for (final s in kLocalTabs)
                if (!kHiddenSections.contains(s))
                  _LocalTab(
                    label: s == YxSection.songs
                        ? context.tr('歌曲')
                        : sectionTitle(context, s),
                    selected: _librarySub == s,
                    onTap: () => _selectLibrarySub(s),
                  ),
            ],
          ),
        ),
        Expanded(child: _page(_librarySub)),
      ],
    );
  }

  /// 窄屏内容区（§7.1 三 Tab），画在内容区 Navigator 的根那一页上。和宽屏
  /// 的 `_section` 各持各的状态：拖窗跨 900px 来回切不会把一边的分区漏到
  /// 另一边。
  Widget _mobileBody() {
    return switch (_mobileTab) {
      _MobileTab.discover => _mobileDiscover(),
      _MobileTab.library => Column(
          children: [
            _libraryHeading(),
            _libraryTabs(),
            Expanded(child: _page(_librarySub)),
          ],
        ),
      _MobileTab.mine => _minePage(),
    };
  }

  /// 窄屏「发现」Tab：顶部并列「发现音乐 / 在线搜歌」切换页签，样式与
  /// 「音乐库」的子标签保持完全一致。
  Widget _mobileDiscover() {
    if (kHiddenSections.contains(YxSection.onlineSearch)) {
      return _titled(YxSection.discover);
    }
    return Column(
      children: [
        Padding(
          // 与 _libraryTabs 同样留白：8 + 12 = 20，字和页面内容左对齐。
          padding: const EdgeInsets.fromLTRB(8, 8, 8, 0),
          child: Row(
            children: [
              for (final s in const [
                YxSection.onlineSearch,
                YxSection.discover,
              ])
                _LocalTab(
                  label: sectionTitle(context, s),
                  selected: _discoverSub == s,
                  height: _mobileTabHeight,
                  onTap: () {
                    if (_discoverSub == s) return;
                    setState(() => _discoverSub = s);
                  },
                ),
              const Spacer(),
              if (_discoverSub == YxSection.onlineSearch &&
                  kAggregatorHasDestinationPicker)
                IconButton(
                  tooltip: context.tr('更改保存位置'),
                  icon: const Icon(Icons.folder_outlined, size: 22),
                  onPressed: () => pickAggregatorDestination(context, ref),
                ),
            ],
          ),
        ),
        Expanded(
          child: _discoverSub == YxSection.onlineSearch
              ? const AggregatorSearchPage(embedded: true, compactHeader: true)
              : _page(_discoverSub),
        ),
      ],
    );
  }

  /// 「音乐库」Tab 的子分区（歌曲 / 专辑 / 艺术家）：页内标签，样子和桌面
  /// 「音乐库」那一排一样（选中主色加粗 + 底下一条短线；2026-12-10 起不用
  /// chips，§7.3 落地注「窄屏的音乐库」）。文件夹是桌面的浏览方式，不进。
  Widget _libraryTabs() {
    return Padding(
      // 标签自己带 12 的左右留白：8 + 12 = 20，字和上面的标题对齐。
      padding: const EdgeInsets.fromLTRB(8, 0, 16, 0),
      child: Row(
        children: [
          for (final s in const [
            YxSection.songs,
            YxSection.albums,
            YxSection.artists,
          ])
            _LocalTab(
              label: s == YxSection.songs
                  ? context.tr('歌曲')
                  : sectionTitle(context, s),
              selected: _librarySub == s,
              height: _mobileTabHeight,
              onTap: () => _selectLibrarySub(s),
            ),
        ],
      ),
    );
  }

  /// 「音乐库」Tab 的标题行：名字 + 曲目数（和桌面那一行同一份信息），静态网页版
  /// 右侧附带紧凑的本地导入与云盘登录入口。
  Widget _libraryHeading() {
    final theme = Theme.of(context);
    final colors = YxColors.of(context);
    final trackCount = _libraryTrackCount();
    return Padding(
      padding: const EdgeInsets.fromLTRB(20, 12, 12, 0),
      child: Row(
        children: [
          Text(sectionTitle(context, YxSection.songs),
              style: theme.textTheme.titleLarge),
          const SizedBox(width: 8),
          Text(
            trackCount == null
                ? ''
                : context.tr('{count} 首', {'count': trackCount}),
            style: theme.textTheme.bodyMedium
                ?.copyWith(color: colors.textSecondary),
          ),
          const Spacer(),
          const WebCloudTopBarControls(compact: true),
        ],
      ),
    );
  }

  /// 「我的」Tab（§7.1 落地注「手机端重排」）：一行图标入口 + 歌单列表，
  /// 内容在 MinePage；四个入口点的二级页还是这里推路由（[_pushSection]）。
  Widget _minePage() => Column(
        children: [
          _heading(context.tr('我的')),
          Expanded(child: MinePage(onOpenSection: _pushSection)),
        ],
      );

  /// 二级页路由（「我的」的四个入口）：内容页是无 Scaffold 的分区 widget，
  /// 这层补 AppBar（标题 + 返回）。「我喜欢的」「最近播放」页面自带头部
  /// （名字就在封面旁边，和桌面不写标题一致），AppBar 不重复写；下载 / 设置
  /// 照旧。
  void _pushSection(YxSection s) {
    final hasHeader = s == YxSection.favorites || s == YxSection.recent;
    // 推到内容区自己的 Navigator 上：壳的 context 在它外面，用
    // Navigator.of(context) 会推到整窗那层去。
    _mobileNavKey.currentState?.push(MaterialPageRoute(
      builder: (context) => Scaffold(
        appBar:
            AppBar(title: hasHeader ? null : Text(sectionTitle(context, s))),
        body: _page(s),
      ),
    ));
  }

  /// 顶栏（当前分区名）+ 分区内容。宽窄两个分支共用。
  Widget _titled(YxSection s, {Widget? page}) {
    return Column(
      children: [
        _heading(sectionTitle(context, s)),
        Expanded(child: page ?? _page(s)),
      ],
    );
  }

  /// 分区的大标题（内容区左上角）。宽屏左边多留一点，和「音乐库」那行对齐。
  Widget _heading(String title) {
    final wide = MediaQuery.of(context).size.width >= 900;
    return Align(
      alignment: Alignment.centerLeft,
      child: Padding(
        padding: EdgeInsets.fromLTRB(wide ? 28 : 20, 16, 20, 4),
        child: Text(title, style: Theme.of(context).textTheme.titleLarge),
      ),
    );
  }

  /// 桌面快捷键（§7.5）：空格播放/暂停、←/→ 快进快退 5 秒、↑/↓ 音量
  /// ±5%、Ctrl+←/→ 上下首、Ctrl+F 聚焦搜索、Ctrl+O 加音乐目录、
  /// Ctrl+Q 退出。autofocus 让空壳一打开就有焦点（否则要先用鼠标点一下
  /// 界面）。
  /// 空格/方向键（含 Ctrl+←/→）在输入框里是打字/挪光标：文本编辑的
  /// 快捷键挂在 WidgetsApp 根上，比这层还远，事件冒泡先到这里——所以
  /// 这几个键走 [_TypingAwareAction]，焦点在输入框里时 disabled，
  /// Shortcuts 回 ignored，事件继续冒给输入框。CallbackShortcuts 做不到
  /// 这点（匹配上就算 handled）。
  /// 包的是整个 Scaffold 而不是只有 body：点过导航栏/Tab 之后焦点落在
  /// 那上面，键盘事件从焦点节点往上冒，只包 body 的话冒不到这层——
  /// 用户点了一下「专辑」再按空格就没反应了，这种半残比没有更糟。
  /// Ctrl+T（转换格式）不在壳层：它的三个入口都带文件上下文（行菜单/
  /// 专辑/文件夹），全局按键没有可转换对象。Esc 也不在壳层：弹层
  /// （对话框/抽屉）自带 Esc 关闭；搜索清空绑在各页的搜索框上（焦点
  /// 在框里时才会清，见 songs_page/discover_page）。↑ / ↓ 这里是音量，
  /// 但曲目表里有选中的行、焦点又在表里时，那两个键先被表拿去挪光标
  /// （track_selection.dart 的 SelectableTrackList，§7.2 落地注「键盘和
  /// 多选」）；那种时候调音量用 Ctrl + ↑ / ↓。
  Widget _withShortcuts(Widget child) {
    _ShellKeyIntent key(VoidCallback callback) => _ShellKeyIntent(callback);
    // Android 首页按返回（§18.7）：默认会销毁 Activity，Flutter 引擎跟着
    // 没了，正在放的歌也就停了。拦下来改成「整个任务退到后台」，和系统
    // 音乐 App 一样；推进来的二级页（专辑详情等）照常返回，不经这里。
    //
    // 窄屏的二级页在内容区自己的 Navigator 上（build 里的 NavigatorPopHandler）：
    // 系统返回到来时这一条和 NavigatorPopHandler 那一条挂在同一页上、都会被
    // 调到，谁先谁后不定。NavigatorPopHandler 调的是内容区 Navigator 的
    // maybePop，它是异步的（先 await 一下才真的 pop），两条回调都跑完之后
    // 二级页才退、层数才减；所以这里按「观察者数着的层数」判断就行：有二级
    // 页时 >0，不退到后台，只让 NavigatorPopHandler 退那一页。
    if (YxPlatform.isAndroid) {
      child = PopScope(
        canPop: false,
        onPopInvokedWithResult: (didPop, _) {
          if (!didPop && _mobileNav.stacked == 0) {
            ref.read(desktopHostProvider).moveTaskToBack();
          }
        },
        child: child,
      );
    }
    return Actions(
      actions: {_ShellKeyIntent: _keyAction},
      child: Shortcuts(
        shortcuts: {
          const SingleActivator(LogicalKeyboardKey.space):
              key(() => ref.read(playerServiceProvider).toggle()),
          const SingleActivator(LogicalKeyboardKey.arrowRight, control: true):
              key(() => ref.read(playerServiceProvider).next()),
          const SingleActivator(LogicalKeyboardKey.arrowLeft, control: true):
              key(() => ref.read(playerServiceProvider).previous()),
          const SingleActivator(LogicalKeyboardKey.arrowRight):
              key(() => _seekBy(5000)),
          const SingleActivator(LogicalKeyboardKey.arrowLeft):
              key(() => _seekBy(-5000)),
          const SingleActivator(LogicalKeyboardKey.arrowUp):
              key(() => _nudgeVolume(0.05)),
          const SingleActivator(LogicalKeyboardKey.arrowDown):
              key(() => _nudgeVolume(-0.05)),
          // 曲目表里有选中的行时，↑ / ↓ 被那张表拿去挪光标（§7.2 落地注
          // 「键盘和多选」）；Ctrl + ↑ / ↓ 任何时候都是音量。
          const SingleActivator(LogicalKeyboardKey.arrowUp, control: true):
              key(() => _nudgeVolume(0.05)),
          const SingleActivator(LogicalKeyboardKey.arrowDown, control: true):
              key(() => _nudgeVolume(-0.05)),
        },
        child: CallbackShortcuts(
          bindings: {
            const SingleActivator(LogicalKeyboardKey.keyF, control: true):
                _focusSearch,
            // 加音乐目录、退进程只有原生上有（网页上没有这两样，design.md §23.4）。
            if (musicFolderAddingSupported)
              const SingleActivator(LogicalKeyboardKey.keyO, control: true):
                  () => addMusicFolder(context, ref),
            if (kAppCanQuit)
              const SingleActivator(LogicalKeyboardKey.keyQ, control: true):
                  _quit,
          },
          child: Focus(autofocus: true, child: child),
        ),
      ),
    );
  }

  /// ←/→（§7.5）：±5 秒。没在播（duration 未知）不动。
  Future<void> _seekBy(int deltaMs) async {
    final service = ref.read(playerServiceProvider);
    final duration = service.durationMs;
    if (duration <= 0) return;
    final target = (service.positionMs + deltaMs).clamp(0, duration);
    await service.seek(target);
  }

  /// ↑/↓（§7.5）：音量 ±5%（线性）。顺手写进 config（§8.2）——和播放栏
  /// 拖音量同一待遇；save 是同步小写，连按也不卡。
  Future<void> _nudgeVolume(double delta) async {
    final service = ref.read(playerServiceProvider);
    final volume = (service.volume + delta).clamp(0.0, 1.0);
    await service.setVolume(volume);
    final config = ref.read(appConfigProvider);
    config.volume = volume;
    await config.save();
  }

  /// Ctrl+F（§7.5）：聚焦搜索框。宽屏的搜索框在顶栏、常驻，搜的是
  /// 曲库——人不在音乐库就先切过去。窄屏聚焦当前 Tab 的搜索框（歌曲 /
  /// 发现）；当前没有搜索框时切到音乐库的歌曲再聚焦——Ctrl+F 的语义是
  /// 「开始搜」，不是「原地举手」。
  ///
  /// 「搜索框在不在场」不能用 node.context 判断：FocusAttachment.detach
  /// 不清 _context（focus_manager.dart 只在 attach 里赋值），切走页面后
  /// 它还是上一页的僵尸 context。分区自己是唯一可靠的真值。
  void _focusSearch() {
    if (MediaQuery.of(context).size.width >= 900) {
      if (!kLocalTabs.contains(_section) || _librarySub != YxSection.songs) {
        _select(YxSection.songs);
      }
      WidgetsBinding.instance.addPostFrameCallback(
          (_) => ref.read(topBarSearchFocusProvider).requestFocus());
      return;
    }
    if (!_hasSearch()) {
      setState(() {
        _mobileTab = _MobileTab.library;
        _librarySub = YxSection.songs;
      });
    }
    // setState 这一帧结束后 node 才挂到新的页上，下一帧再要焦点。
    final node = ref.read(searchFocusProvider);
    WidgetsBinding.instance.addPostFrameCallback((_) => node.requestFocus());
  }

  /// 窄屏当前 Tab 有没有搜索框（Ctrl+F 判断用）：歌曲/发现有，音乐库的
  /// 别的子分区和「我的」没有。
  bool _hasSearch() {
    final YxSection? section = switch (_mobileTab) {
      _MobileTab.discover => YxSection.discover,
      _MobileTab.library => _librarySub,
      _MobileTab.mine => null,
    };
    return section == YxSection.songs || section == YxSection.discover;
  }

  /// Ctrl+Q（§7.5）/ 托盘菜单「退出」：断点/lastSession 落盘（§6.3 退出即
  /// 写）再退进程。托盘图标要先删，否则通知区留个幽灵图标。
  Future<void> _quit() async {
    await _shutdown();
    await _tray.dispose();
    await _media.dispose();
    exitProcess();
  }

  /// 退出前的收尾（Ctrl+Q / 关窗共用）：播放器先落盘、关后端，再关核心
  /// （CoreClient.dispose：先停扫描再 yx_shutdown，§4.5）——直接 exit
  /// 的话核心的线程和库连接都是被硬掐掉的。
  /// 跨设备播放接力夹在中间（design.md §21.4）：趁播放器还在，先把「本机没在播
  /// 了」写进本机那一行；播放器关掉（声音停了）之后再把这一行推出去，最多等
  /// 几秒——反过来的话，网速慢的时候退出要多听好几秒歌。
  /// 每一步单独兜：前一步炸了也要让后面的有机会跑，退出本身不能被拦住。
  Future<void> _shutdown() => _shutdownFuture ??= () async {
        // 先立刻隐藏主窗口 / 悬浮歌词并撤下托盘与媒体卡片：用户点 × 或 Ctrl+Q 时
        // 界面瞬间关闭无卡顿感，断点落盘、播放器释放与后台收尾在隐藏后安全跑完。
        final host = ref.read(desktopHostProvider);
        if (host.supported) {
          unawaited(host.hideWindow());
          unawaited(host.hideFloatingLyrics());
        }
        unawaited(_tray.dispose());
        unawaited(_media.dispose());

        final player = ref.read(playerServiceProvider);
        final relay = ref.read(relayControllerProvider);
        try {
          await relay?.prepareQuit();
        } on Object catch (e) {
          debugPrint('退出：接力的播放状态没写下来：$e');
        }
        try {
          await player.shutdown().timeout(const Duration(seconds: 2));
        } on Object catch (e) {
          debugPrint('退出：播放器收尾失败：$e');
        }
        try {
          await relay?.syncOnQuit();
        } on Object catch (e) {
          debugPrint('退出：接力的最后一轮同步没跑完：$e');
        }
        // 网页服务要在核心之前收掉：它拿的是这个核心，浏览器还连着的时候核心
        // 先没了，那头的请求会撞上「核心已经关了」。没开过网页访问时不做事。
        try {
          await stopWebAccessOnQuit(ref).timeout(const Duration(seconds: 2));
        } on Object catch (e) {
          debugPrint('退出：网页服务没收住：$e');
        }
        try {
          await ref
              .read(coreClientProvider)
              .dispose()
              .timeout(const Duration(seconds: 2));
        } on Object catch (e) {
          debugPrint('退出：核心收尾失败：$e');
        }
      }();

  /// 窄屏底部 Tab 实际列出的那几个（§7.1：发现 / 音乐库 / 我的；网页上没有
  /// 「发现」，design.md §23.4）。顺序即枚举顺序，[NavigationBar] 的下标按它算。
  static final _mobileTabs = [
    if (!kHiddenSections.contains(YxSection.discover)) _MobileTab.discover,
    _MobileTab.library,
    _MobileTab.mine,
  ];

  /// 窄屏底部 Tab（§7.1：发现 / 音乐库 / 我的）。没有单独的「播放列表」
  /// Tab：歌单列表在「我的」里（§13.1）。
  Widget _mobileNavBar() {
    return NavigationBar(
      selectedIndex: _mobileTabs.indexOf(_mobileTab),
      onDestinationSelected: _selectMobileTab,
      destinations: [
        for (final tab in _mobileTabs)
          switch (tab) {
            _MobileTab.discover => NavigationDestination(
                icon: const Icon(Icons.travel_explore_outlined),
                selectedIcon: const Icon(Icons.travel_explore),
                label: context.tr('发现')),
            _MobileTab.library => NavigationDestination(
                icon: const Icon(Icons.library_music_outlined),
                selectedIcon: const Icon(Icons.library_music),
                label: context.tr('音乐库')),
            _MobileTab.mine => NavigationDestination(
                icon: const Icon(Icons.person_outline),
                selectedIcon: const Icon(Icons.person),
                label: context.tr('我的')),
          },
      ],
    );
  }

  /// 换底部 Tab。内容区上还压着二级页时先退回内容区的根（二级页开着时
  /// 底栏已经让位，这里只是兜底：真要换 Tab 就不该带着别的 Tab 的二级页）。
  void _selectMobileTab(int index) {
    _mobileNavKey.currentState?.popUntil((route) => route.isFirst);
    setState(() => _mobileTab = _mobileTabs[index]);
  }
}

/// 窄屏内容区那个 Navigator 的观察者（[_AppShellState._mobileNav]）：记着
/// 上面压了几页二级页（底栏让不让位看它），同时把同样的数记进全局的
/// [routeDepthProvider]——自绘标题栏那一条要让出来给二级页的 AppBar 点
/// （window_frame.dart 的 CaptionStripGuard 只看这个数；根 navigator 那边
/// 由 RouteDepthObserver 记，两个各管各的层数、加在同一个数上）。
///
/// 框架在推、退、移除的那一下同步通知（都在 NavigatorState 的同一次操作
/// 里）；换页（pushReplacement）少一页多一页，层数不变。内容区 Navigator
/// 被整个拆掉（窗口拖宽）时框架不会逐页通知，剩下的层数由 [release] 一次
/// 退掉。
class _MobileNavObserver extends NavigatorObserver {
  _MobileNavObserver({required this.depth, required this.onStacked});

  /// 全局层数（routeDepthProvider）的 notifier。initState 里从 ref 取一次，
  /// 之后的改动都经它——观察者不持有 WidgetRef（壳拆了以后 ref 不能用）。
  final StateController<int> depth;

  /// 压着的二级页数变了（已经 >0 或回到 0）。
  final ValueChanged<int> onStacked;

  int _stacked = 0;

  /// 现在压着几页。
  int get stacked => _stacked;

  void _bump(int delta) {
    _stacked = (_stacked + delta).clamp(0, 1000);
    depth.state = (depth.state + delta).clamp(0, 1000);
    onStacked(_stacked);
  }

  @override
  void didPush(Route<dynamic> route, Route<dynamic>? previousRoute) {
    // 第一页是内容区自己（previousRoute 为 null），不算二级页。
    if (previousRoute != null) _bump(1);
  }

  @override
  void didPop(Route<dynamic> route, Route<dynamic>? previousRoute) => _bump(-1);

  @override
  void didRemove(Route<dynamic> route, Route<dynamic>? previousRoute) =>
      _bump(-1);

  /// pushReplacement 走这里：少一页多一页，层数不变。
  @override
  void didReplace({Route<dynamic>? newRoute, Route<dynamic>? oldRoute}) {}

  /// Navigator 整个拆掉时把没退的层数退回去；已经退完就不动。
  void release() {
    if (_stacked > 0) _bump(-_stacked);
  }
}

/// NavigationBar）。歌单列表在「我的」里，没有单独的「播放列表」Tab
/// （2026-12-10 用户同意并掉，§13.1）。
enum _MobileTab { discover, library, mine }

/// 手机上「音乐库」页内标签那一排的高度（桌面用的是顶栏的高度，手机上
/// 没有顶栏，矮一点、离上面的标题近一点）。
const _mobileTabHeight = 44.0;

/// 「音乐库」的页内标签（歌曲 / 专辑 / 艺术家 / 文件夹）：选中时字是
/// 主色、加粗，底下压一条 3px 的圆角短线；平时是次级色。桌面那排在顶栏
/// 的高度里，手机上矮一点（[_mobileTabHeight]）。
class _LocalTab extends StatelessWidget {
  const _LocalTab({
    required this.label,
    required this.selected,
    required this.onTap,
    this.height = YxShell.topBarHeight,
  });

  final String label;
  final bool selected;
  final VoidCallback onTap;

  /// 整个标签的高度（点得着的范围）。
  final double height;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = YxColors.of(context);
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(6),
      hoverColor: colors.fill,
      highlightColor: colors.fill,
      child: SizedBox(
        height: height,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 12),
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Text(
                label,
                style: theme.textTheme.labelLarge?.copyWith(
                  color: selected ? colors.primary : colors.textSecondary,
                  fontWeight: selected ? FontWeight.w600 : FontWeight.w400,
                ),
              ),
              const SizedBox(height: 6),
              // 没选中时也占着位，字不会上下跳。
              Container(
                width: 20,
                height: 3,
                decoration: BoxDecoration(
                  color: selected ? colors.primary : Colors.transparent,
                  borderRadius: BorderRadius.circular(2),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// 壳层的「裸键」快捷键（空格/方向键）。回调随 intent 带进来，一个
/// Action 类型就够了。
class _ShellKeyIntent extends Intent {
  const _ShellKeyIntent(this.callback);

  final VoidCallback callback;
}

/// 焦点在输入框里时 disabled：Shortcuts 拿到 disabled 的 action 会回
/// ignored，按键继续冒泡给文本编辑（_withShortcuts 的注）。
class _TypingAwareAction extends Action<_ShellKeyIntent> {
  @override
  bool isEnabled(_ShellKeyIntent intent) {
    final context = FocusManager.instance.primaryFocus?.context;
    if (context == null) return true;
    return context.widget is! EditableText &&
        context.findAncestorWidgetOfExactType<EditableText>() == null;
  }

  @override
  Object? invoke(_ShellKeyIntent intent) {
    intent.callback();
    return null;
  }
}
