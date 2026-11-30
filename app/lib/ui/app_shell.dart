// §7.1 的布局骨架：桌面（≥900px）左侧导航栏 + 内容区，移动端底部 Tab；
// 底部播放栏（§7.1 / M3）挂在 Scaffold 的 bottomNavigationBar 位置——
// wide 时内容列的末端、窄屏时和底部 Tab 叠在 SafeArea 里。
//
// 播放栏的 SnackBar 提示（「无法播放 X，已跳到下一首」）在这层订阅
// service.notices：壳是唯一常驻的 widget，提示不会跟着分区切换丢。
//
// 「发现」「下载」（M5）已启用；移动端的完整导航重构（发现/音乐库/播放
// 列表/我的，§7.1）仍然后置——现在窄屏上这两个分区和收藏/歌单一样进不去。
import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../playback/player_providers.dart';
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

  StreamSubscription<String>? _noticesSub;

  @override
  void initState() {
    super.initState();
    // 播放栏的提示（§6.3 解码失败等）→ SnackBar。壳常驻，订阅不丢。
    _noticesSub =
        ref.read(playerServiceProvider).notices.listen((message) {
      // 事件可能在 shell 拆到一半时才到（dispose 竞态），mounted 先判。
      if (!mounted) return;
      ScaffoldMessenger.maybeOf(context)
          ?.showSnackBar(SnackBar(content: Text(message)));
    });
  }

  @override
  void dispose() {
    unawaited(_noticesSub?.cancel());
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

  /// 窄屏上折叠后的分区（桌面 only 的分区退回歌曲页）。见 build 的移动端
  /// 分支注释。
  YxSection get _shownSection => switch (_section) {
        YxSection.discover ||
        YxSection.folders ||
        YxSection.favorites ||
        YxSection.recent ||
        YxSection.playlists ||
        YxSection.downloads => YxSection.songs,
        _ => _section,
      };

  @override
  Widget build(BuildContext context) {
    final wide = MediaQuery.of(context).size.width >= 900;
    // §7.1 底部播放栏：桌面放在内容列末端（rail 全高）；窄屏见下面
    // bottomNavigationBar。
    final body = Column(
      children: [
        Expanded(child: _titled(wide ? _section : _shownSection)),
        if (wide) const PlayerBar(),
      ],
    );
    final withShortcuts = _withShortcuts(body);

    if (wide) {
      return Scaffold(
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
                    const Icon(Icons.graphic_eq, color: YxColors.primary),
                    const SizedBox(width: 8),
                    Text('音匣',
                        style: Theme.of(context).textTheme.titleMedium),
                  ],
                ),
              ),
              // §7.4：扫描进度挂在侧边栏底部，不阻塞浏览。
              trailing: const Expanded(child: Align(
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
            Expanded(child: withShortcuts),
          ],
        ),
      );
    }

    // 移动端（<900px，§7.1）：底部 4 个 Tab。文件夹页是桌面浏览方式（§7.2），
    // 窄屏上退回歌曲页；发现/下载/我喜欢的/最近播放/播放列表同样只在桌面
    // rail 进——移动端的完整导航（发现/音乐库/播放列表/我的，§7.1）后置到
    // 移动端适配那一步一起做，现在先不做「半套」底部 Tab。
    return Scaffold(
      // 窄屏（§7.1）：播放栏压在底部 Tab 上面。
      body: withShortcuts,
      bottomNavigationBar: Column(
        mainAxisSize: MainAxisSize.min,
        children: [const PlayerBar(), _mobileNavBar()],
      ),
    );
  }

  /// 顶栏（当前分区名）+ 分区内容。宽窄两个分支共用。
  Widget _titled(YxSection s) {
    return Column(
      children: [
        Align(
          alignment: Alignment.centerLeft,
          child: Padding(
            padding: const EdgeInsets.fromLTRB(20, 16, 20, 4),
            child: Text(_titles[s]!,
                style: Theme.of(context).textTheme.titleLarge),
          ),
        ),
        Expanded(child: _page(s)),
      ],
    );
  }

  /// 桌面快捷键（§6.3）：空格播放/暂停，Ctrl+←/→ 上一首/下一首。焦点
  /// 在输入框里时按键先被输入框吃掉，不会误触；autofocus 让空壳一打开
  /// 就有焦点（否则要先用鼠标点一下界面）。
  Widget _withShortcuts(Widget child) {
    return CallbackShortcuts(
      bindings: {
        const SingleActivator(LogicalKeyboardKey.space): () =>
            ref.read(playerServiceProvider).toggle(),
        const SingleActivator(LogicalKeyboardKey.arrowRight, control: true):
            () => ref.read(playerServiceProvider).next(),
        const SingleActivator(LogicalKeyboardKey.arrowLeft, control: true):
            () => ref.read(playerServiceProvider).previous(),
      },
      child: Focus(autofocus: true, child: child),
    );
  }

  /// 导航索引 → 分区。rail 的条目和枚举一一对应（含 M5 的发现/下载），
  /// 索引就是枚举序号。
  int _railIndex(YxSection s) {
    return s.index;
  }

  /// 窄屏底部 Tab。索引和枚举序号错开（没有文件夹项），显式映射。
  Widget _mobileNavBar() {
    return NavigationBar(
      selectedIndex: switch (_shownSection) {
        YxSection.songs => 0,
        YxSection.albums => 1,
        YxSection.artists => 2,
        _ => 3,
      },
      onDestinationSelected: (i) =>
          setState(() => _section = switch (i) {
                0 => YxSection.songs,
                1 => YxSection.albums,
                2 => YxSection.artists,
                _ => YxSection.settings,
              }),
      destinations: const [
        NavigationDestination(
            icon: Icon(Icons.music_note_outlined),
            selectedIcon: Icon(Icons.music_note),
            label: '歌曲'),
        NavigationDestination(
            icon: Icon(Icons.album_outlined),
            selectedIcon: Icon(Icons.album),
            label: '专辑'),
        NavigationDestination(
            icon: Icon(Icons.person_outline),
            selectedIcon: Icon(Icons.person),
            label: '艺术家'),
        NavigationDestination(
            icon: Icon(Icons.settings_outlined),
            selectedIcon: Icon(Icons.settings),
            label: '设置'),
      ],
    );
  }
}

