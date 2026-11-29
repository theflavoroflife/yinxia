// §7.1 的布局骨架：桌面（≥900px）左侧导航栏 + 内容区，移动端底部 Tab。
// 播放栏（§7.1 底部那条）是 M3 media_kit 的事，壳里先不占位。
//
// 「发现」「下载」（M5）已启用；移动端的完整导航重构（发现/音乐库/播放
// 列表/我的，§7.1）仍然后置——现在窄屏上这两个分区和收藏/歌单一样进不去。
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import 'common/views.dart';
import 'discover/discover_page.dart';
import 'downloads/downloads_page.dart';
import 'library/albums_page.dart';
import 'library/artists_page.dart';
import 'library/folders_page.dart';
import 'library/songs_page.dart';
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
    final body = Column(
      children: [
        // 顶栏：当前分区名。搜索在歌曲页里（搜的是列表，不是全局）。
        Align(
          alignment: Alignment.centerLeft,
          child: Padding(
            padding: const EdgeInsets.fromLTRB(20, 16, 20, 4),
            child: Text(_titles[_section]!,
                style: Theme.of(context).textTheme.titleLarge),
          ),
        ),
        Expanded(child: _page(_section)),
      ],
    );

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
            Expanded(child: body),
          ],
        ),
      );
    }

    // 移动端（<900px，§7.1）：底部 4 个 Tab。文件夹页是桌面浏览方式（§7.2），
    // 窄屏上退回歌曲页；发现/下载/我喜欢的/最近播放/播放列表同样只在桌面
    // rail 进——移动端的完整导航（发现/音乐库/播放列表/我的，§7.1）后置到
    // 移动端适配那一步一起做，现在先不做「半套」底部 Tab。
    final shown = switch (_section) {
      YxSection.discover ||
      YxSection.folders ||
      YxSection.favorites ||
      YxSection.recent ||
      YxSection.playlists ||
      YxSection.downloads => YxSection.songs,
      _ => _section,
    };
    return Scaffold(
      body: Column(
        children: [
          Align(
            alignment: Alignment.centerLeft,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(20, 16, 20, 4),
              child: Text(_titles[shown]!,
                  style: Theme.of(context).textTheme.titleLarge),
            ),
          ),
          Expanded(child: _page(shown)),
        ],
      ),
      bottomNavigationBar: NavigationBar(
        // 底部 Tab 的索引和枚举序号错开（没有文件夹项），显式映射。
        selectedIndex: switch (shown) {
          YxSection.songs => 0,
          YxSection.albums => 1,
          YxSection.artists => 2,
          _ => 3,
        },
        onDestinationSelected: (i) => setState(() => _section = switch (i) {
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
      ),
    );
  }

  /// 导航索引 → 分区。rail 的条目和枚举一一对应（含 M5 的发现/下载），
  /// 索引就是枚举序号。
  int _railIndex(YxSection s) {
    return s.index;
  }
}
