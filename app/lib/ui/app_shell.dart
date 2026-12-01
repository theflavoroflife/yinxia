// §7.1 的布局骨架：桌面（≥900px）左侧导航栏 + 内容区；移动端（<900px）
// 底部 4 Tab：发现 / 音乐库 / 播放列表 / 我的。「音乐库」Tab 里用 chips
// 切歌曲/专辑/艺术家（文件夹是桌面浏览方式，§7.2，窄屏不进）；「我的」
// 是落地列表，四项（我喜欢的/最近播放/下载/设置）Navigator.push 进带
// AppBar 的二级页——内容页都是壳的内嵌分区，路由这层补 Scaffold。
//
// 播放栏（§7.1 / M3）挂在 Scaffold 的 bottomNavigationBar 位置（窄屏常驻
// MiniPlayer，压在底部 Tab 上面）；wide 时在内容列末端（rail 全高）。点
// 播放栏的封面/标题进全屏播放页（PlayerPage）。
//
// 播放栏的 SnackBar 提示（「无法播放 X，已跳到下一首」）在这层订阅
// service.notices：壳是唯一常驻的 widget，提示不会跟着分区切换丢。
import 'dart:async';
import 'dart:io';
import 'dart:ui' show AppExitResponse;

import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../config/providers.dart';
import '../core/models/track.dart';
import '../features/library/providers.dart'
    show coreClientProvider, libraryRepositoryProvider, folderWatcherProvider;
import '../features/settings/diagnostics.dart';
import '../features/settings/providers.dart' show appInfoProvider;
import '../features/sync/providers.dart' show syncSchedulerProvider;
import '../platform/desktop_host.dart';
import '../platform/media_controls.dart';
import '../platform/tray_controller.dart';
import '../playback/player_providers.dart';
import 'common/actions.dart';
import 'common/search_focus.dart';
import 'common/views.dart';
import 'discover/discover_page.dart';
import 'downloads/downloads_page.dart';
import 'library/albums_page.dart';
import 'library/artists_page.dart';
import 'library/folders_page.dart';
import 'library/songs_page.dart';
import 'playback/player_bar.dart';
import 'playlist/favorites_page.dart';
import 'playlist/playlists_page.dart';
import 'playlist/recent_page.dart';
import 'settings/settings_page.dart';
import 'theme/theme.dart';

/// 当前显示的分区。顺序即桌面 rail 的可用条目顺序（设置殿后）。
enum YxSection {
  discover,
  songs,
  albums,
  artists,
  folders,
  favorites,
  recent,
  playlists,
  downloads,
  settings,
}

class AppShell extends ConsumerStatefulWidget {
  const AppShell({super.key});

  @override
  ConsumerState<AppShell> createState() => _AppShellState();
}

class _AppShellState extends ConsumerState<AppShell> {
  YxSection _section = YxSection.songs;

  /// 窄屏底部 Tab（§7.1）：0 发现 / 1 音乐库 / 2 播放列表 / 3 我的。
  /// 默认音乐库——本地曲库是主场景（和桌面落在歌曲页一致）。
  int _mobileTab = 1;

  /// 「音乐库」Tab 内的子分区：歌曲 / 专辑 / 艺术家（文件夹桌面 only）。
  YxSection _librarySub = YxSection.songs;

  StreamSubscription<String>? _noticesSub;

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

  final _keyAction = _TypingAwareAction();

  @override
  void initState() {
    super.initState();
    _lifecycle = AppLifecycleListener(onExitRequested: () async {
      // §7.6：关窗 ≠ 退出。托盘接住就取消退出，播放不断。
      if (await _tray.hideToTray(ref.read(appConfigProvider))) {
        return AppExitResponse.cancel;
      }
      await _shutdown();
      return AppExitResponse.exit;
    });
    // 播放栏的提示（§6.3 解码失败等）→ SnackBar。壳常驻，订阅不丢。
    _noticesSub = ref.read(playerServiceProvider).notices.listen((message) {
      // 事件可能在 shell 拆到一半时才到（dispose 竞态），mounted 先判。
      if (!mounted) return;
      ScaffoldMessenger.maybeOf(context)
          ?.showSnackBar(SnackBar(content: Text(message)));
    });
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
    _media = MediaControlsController(
      host: ref.read(desktopHostProvider),
      player: ref.read(playerServiceProvider),
      coverPath: (track) =>
          ref.read(libraryRepositoryProvider).coverPath(track.id, px: 320),
      // FR-5.6：拔耳机暂停，设置页「播放」卡可关。
      pauseOnDeviceChange: () =>
          ref.read(appConfigProvider).playbackPauseOnUnplug,
    );
    unawaited(_media.start());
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
    // §7.4「提示导出日志」的启动检测：上次会话留了崩溃记录 → 引导导出。
    // listenManual 而不是 read(.future)：appInfoProvider 是 autoDispose，
    // 没人监听的话算完就拆，future 可能等不到结果。
    ref.listenManual<AsyncValue<Map<String, dynamic>>>(
      appInfoProvider,
      (previous, next) {
        // 核心没起来（app.info 失败）时静默跳过——设置页的日志卡还在。
        next.maybeWhen(data: _onAppInfo, orElse: () {});
      },
    );
  }

  /// appInfo 回话了：有没提示过的崩溃记录就弹。dataDir 从核心来（main
  /// 传给它的就是真目录，§8.1），不自己再猜一遍。
  void _onAppInfo(Map<String, dynamic> info) {
    final dataDir = info['dataDir']?.toString() ?? '';
    if (dataDir.isEmpty) return;
    final names = previousCrashes('$dataDir${Platform.pathSeparator}crash');
    if (names.isEmpty) return;
    // appInfo 是异步到的（晚于首帧也常见）：弹窗别跟 build 抢帧。
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _showCrashPrompt(dataDir, names);
    });
  }

  /// 「上次似乎异常退出了」引导（§7.4）。两个按钮都先记账再干活：看过
  /// 这个提示就算处理过了（选目录时取消也一样）——文件本身还在
  /// crash\ 里，设置页想导随时还能导。
  void _showCrashPrompt(String dataDir, List<String> names) {
    final crashDir = '$dataDir${Platform.pathSeparator}crash';
    showDialog<void>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('上次似乎异常退出了'),
        content: Text(
          '留有 ${names.length} 份崩溃记录。遇到问题的话，导出发回来能帮着排障；'
          '不需要就忽略。',
        ),
        actions: [
          TextButton(
            onPressed: () {
              acknowledgeCrashes(crashDir, names);
              Navigator.pop(dialogContext);
            },
            child: const Text('知道了'),
          ),
          FilledButton.tonal(
            onPressed: () async {
              acknowledgeCrashes(crashDir, names);
              Navigator.pop(dialogContext);
              // 弹窗先关再导：SnackBar 在弹窗底下看着糟；context 用壳的
              // （dialog 的 context 关了就 unmounted）。
              await exportDiagnostics(context, dataDir);
            },
            child: const Text('导出日志…'),
          ),
        ],
      ),
    );
  }

  @override
  void dispose() {
    _lifecycle.dispose();
    unawaited(_noticesSub?.cancel());
    unawaited(_tray.dispose());
    unawaited(_media.dispose());
    super.dispose();
  }

  static const _titles = {
    YxSection.discover: '发现',
    YxSection.songs: '歌曲',
    YxSection.albums: '专辑',
    YxSection.artists: '艺术家',
    YxSection.folders: '文件夹',
    YxSection.favorites: '我喜欢的',
    YxSection.recent: '最近播放',
    YxSection.playlists: '播放列表',
    YxSection.downloads: '下载',
    YxSection.settings: '设置',
  };

  Widget _page(YxSection s) => switch (s) {
        YxSection.discover => const DiscoverPage(),
        YxSection.songs => const SongsPage(),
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
    // 监视文件夹（§13.1）同理：非 autoDispose，壳读一次活到退出。
    ref.watch(folderWatcherProvider);
    // §7.1 底部播放栏：桌面放在内容列末端（rail 全高）；窄屏见下面
    // bottomNavigationBar。
    final body = Column(
      children: [
        Expanded(child: wide ? _titled(_section) : _mobileBody()),
        if (wide) const PlayerBar(),
      ],
    );

    if (wide) {
      return _withShortcuts(Scaffold(
        body: Row(
          children: [
            NavigationRail(
              extended: true,
              minExtendedWidth: 200,
              selectedIndex: _railIndex(_section),
              onDestinationSelected: (i) =>
                  setState(() => _section = YxSection.values[i]),
              leading: Padding(
                padding: const EdgeInsets.fromLTRB(16, 16, 16, 24),
                child: Row(
                  children: [
                    Icon(Icons.graphic_eq, color: YxColors.of(context).primary),
                    const SizedBox(width: 8),
                    Text('音匣', style: Theme.of(context).textTheme.titleMedium),
                  ],
                ),
              ),
              // §7.4：扫描进度挂在侧边栏底部，不阻塞浏览。
              trailing: const Expanded(
                  child: Align(
                alignment: Alignment.bottomLeft,
                child: ScanProgressStrip(),
              )),
              destinations: const [
                NavigationRailDestination(
                  icon: Icon(Icons.travel_explore_outlined),
                  selectedIcon: Icon(Icons.travel_explore),
                  label: Text('发现'),
                ),
                NavigationRailDestination(
                  icon: Icon(Icons.music_note_outlined),
                  selectedIcon: Icon(Icons.music_note),
                  label: Text('歌曲'),
                ),
                NavigationRailDestination(
                  icon: Icon(Icons.album_outlined),
                  selectedIcon: Icon(Icons.album),
                  label: Text('专辑'),
                ),
                NavigationRailDestination(
                  icon: Icon(Icons.person_outline),
                  selectedIcon: Icon(Icons.person),
                  label: Text('艺术家'),
                ),
                NavigationRailDestination(
                  icon: Icon(Icons.folder_outlined),
                  selectedIcon: Icon(Icons.folder),
                  label: Text('文件夹'),
                ),
                NavigationRailDestination(
                  icon: Icon(Icons.favorite_outline),
                  selectedIcon: Icon(Icons.favorite),
                  label: Text('我喜欢的'),
                ),
                NavigationRailDestination(
                  icon: Icon(Icons.history),
                  selectedIcon: Icon(Icons.history),
                  label: Text('最近播放'),
                ),
                NavigationRailDestination(
                  icon: Icon(Icons.queue_music),
                  selectedIcon: Icon(Icons.queue_music),
                  label: Text('播放列表'),
                ),
                NavigationRailDestination(
                  icon: Icon(Icons.download_outlined),
                  selectedIcon: Icon(Icons.download),
                  label: Text('下载'),
                ),
                NavigationRailDestination(
                  icon: Icon(Icons.settings_outlined),
                  selectedIcon: Icon(Icons.settings),
                  label: Text('设置'),
                ),
              ],
            ),
            const VerticalDivider(width: 1),
            Expanded(child: body),
          ],
        ),
      ));
    }

    // 移动端（<900px，§7.1）：底部 4 Tab，内容见 _mobileBody()。
    // 窄屏（§7.1）：播放栏（MiniPlayer）压在底部 Tab 上面。
    return _withShortcuts(Scaffold(
      // 手机上内容从状态栏下面开始（不然标题压在时间/信号上）；底部由
      // PlayerBar / NavigationBar 自己处理手势条。
      body: SafeArea(bottom: false, child: body),
      bottomNavigationBar: Column(
        mainAxisSize: MainAxisSize.min,
        children: [const PlayerBar(), _mobileNavBar()],
      ),
    ));
  }

  /// 窄屏内容区（§7.1 四 Tab）。和宽屏的 `_section` 各持各的状态：
  /// 拖窗跨 900px 来回切不会把一边的分区漏到另一边。
  Widget _mobileBody() {
    return switch (_mobileTab) {
      0 => _titled(YxSection.discover),
      1 => Column(
          children: [
            _heading('音乐库'),
            _libraryChips(),
            Expanded(child: _page(_librarySub)),
          ],
        ),
      2 => _titled(YxSection.playlists),
      _ => _minePage(),
    };
  }

  /// 「音乐库」Tab 的子分区 chips（歌曲/专辑/艺术家）。
  Widget _libraryChips() {
    Widget chip(String label, YxSection s) => ChoiceChip(
          label: Text(label),
          selected: _librarySub == s,
          onSelected: (_) => setState(() => _librarySub = s),
        );
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 4, 16, 0),
      child: Row(
        children: [
          chip('歌曲', YxSection.songs),
          const SizedBox(width: 8),
          chip('专辑', YxSection.albums),
          const SizedBox(width: 8),
          chip('艺术家', YxSection.artists),
        ],
      ),
    );
  }

  /// 「我的」Tab（§7.1）：落地列表，四项 push 进二级页。
  Widget _minePage() {
    Widget entry(IconData icon, YxSection s) => ListTile(
          leading: Icon(icon),
          title: Text(_titles[s]!),
          onTap: () => _pushSection(s),
        );
    return Column(
      children: [
        _heading('我的'),
        Expanded(
          child: ListView(
            children: [
              entry(Icons.favorite_outline, YxSection.favorites),
              entry(Icons.history, YxSection.recent),
              entry(Icons.download_outlined, YxSection.downloads),
              entry(Icons.settings_outlined, YxSection.settings),
            ],
          ),
        ),
      ],
    );
  }

  /// 二级页路由（「我的」的四项）：内容页是无 Scaffold 的分区 widget，
  /// 这层补 AppBar（标题 + 返回）。
  void _pushSection(YxSection s) {
    Navigator.of(context).push(MaterialPageRoute(
      builder: (_) => Scaffold(
        appBar: AppBar(title: Text(_titles[s]!)),
        body: _page(s),
      ),
    ));
  }

  /// 顶栏（当前分区名）+ 分区内容。宽窄两个分支共用。
  Widget _titled(YxSection s) {
    return Column(
      children: [
        _heading(_titles[s]!),
        Expanded(child: _page(s)),
      ],
    );
  }

  /// 顶栏标题。
  Widget _heading(String title) {
    return Align(
      alignment: Alignment.centerLeft,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(20, 16, 20, 4),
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
  /// 在框里时才会清，见 songs_page/discover_page）。
  Widget _withShortcuts(Widget child) {
    _ShellKeyIntent key(VoidCallback callback) => _ShellKeyIntent(callback);
    // Android 首页按返回（§18.7）：默认会销毁 Activity，Flutter 引擎跟着
    // 没了，正在放的歌也就停了。拦下来改成「整个任务退到后台」，和系统
    // 音乐 App 一样；推进来的二级页（专辑详情等）照常返回，不经这里。
    if (Platform.isAndroid) {
      child = PopScope(
        canPop: false,
        onPopInvokedWithResult: (didPop, _) {
          if (!didPop) ref.read(desktopHostProvider).moveTaskToBack();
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
        },
        child: CallbackShortcuts(
          bindings: {
            const SingleActivator(LogicalKeyboardKey.keyF, control: true):
                _focusSearch,
            const SingleActivator(LogicalKeyboardKey.keyO, control: true): () =>
                addMusicFolder(context, ref),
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

  /// Ctrl+F（§7.5）：聚焦当前分区的搜索框（歌曲/发现）。当前分区没有
  /// 搜索框时切到歌曲页再聚焦——Ctrl+F 的语义是「开始搜」，不是「原地
  /// 举手」。
  ///
  /// 「搜索框在不在场」不能用 node.context 判断：FocusAttachment.detach
  /// 不清 _context（focus_manager.dart 只在 attach 里赋值），切走页面后
  /// 它还是上一页的僵尸 context。分区自己是唯一可靠的真值。
  void _focusSearch() {
    if (!_hasSearch()) {
      setState(() {
        if (MediaQuery.of(context).size.width >= 900) {
          _section = YxSection.songs;
        } else {
          _mobileTab = 1;
          _librarySub = YxSection.songs;
        }
      });
    }
    // setState 这一帧结束后 node 才挂到新的页上，下一帧再要焦点。
    final node = ref.read(searchFocusProvider);
    WidgetsBinding.instance.addPostFrameCallback((_) => node.requestFocus());
  }

  /// 当前分区有没有搜索框（Ctrl+F 判断用）：歌曲/发现有，别处没有。
  bool _hasSearch() {
    final wide = MediaQuery.of(context).size.width >= 900;
    final section = wide
        ? _section
        : switch (_mobileTab) {
            0 => YxSection.discover, // 发现 Tab
            1 => _librarySub, // 音乐库 Tab 的子分区
            _ => YxSection.playlists, // 播放列表/我的：没有
          };
    return section == YxSection.songs || section == YxSection.discover;
  }

  /// Ctrl+Q（§7.5）/ 托盘菜单「退出」：断点/lastSession 落盘（§6.3 退出即
  /// 写）再退进程。托盘图标要先删，否则通知区留个幽灵图标。
  Future<void> _quit() async {
    await _shutdown();
    await _tray.dispose();
    await _media.dispose();
    exit(0);
  }

  /// 退出前的收尾（Ctrl+Q / 关窗共用）：播放器先落盘、关后端，再关核心
  /// （CoreClient.dispose：先停扫描再 yx_shutdown，§4.5）——直接 exit
  /// 的话核心的线程和库连接都是被硬掐掉的。
  /// 每一步单独兜：前一步炸了也要让后面的有机会跑，退出本身不能被拦住。
  Future<void> _shutdown() => _shutdownFuture ??= () async {
        try {
          await ref.read(playerServiceProvider).shutdown();
        } on Object catch (e) {
          debugPrint('退出：播放器收尾失败：$e');
        }
        try {
          await ref.read(coreClientProvider).dispose();
        } on Object catch (e) {
          debugPrint('退出：核心收尾失败：$e');
        }
      }();

  /// 导航索引 → 分区。rail 的条目和枚举一一对应（含 M5 的发现/下载），
  /// 索引就是枚举序号。
  int _railIndex(YxSection s) {
    return s.index;
  }

  /// 窄屏底部 Tab（§7.1：发现 / 音乐库 / 播放列表 / 我的）。
  Widget _mobileNavBar() {
    return NavigationBar(
      selectedIndex: _mobileTab,
      onDestinationSelected: (i) => setState(() => _mobileTab = i),
      destinations: const [
        NavigationDestination(
            icon: Icon(Icons.travel_explore_outlined),
            selectedIcon: Icon(Icons.travel_explore),
            label: '发现'),
        NavigationDestination(
            icon: Icon(Icons.library_music_outlined),
            selectedIcon: Icon(Icons.library_music),
            label: '音乐库'),
        NavigationDestination(
            icon: Icon(Icons.queue_music),
            selectedIcon: Icon(Icons.queue_music),
            label: '播放列表'),
        NavigationDestination(
            icon: Icon(Icons.person_outline),
            selectedIcon: Icon(Icons.person),
            label: '我的'),
      ],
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
