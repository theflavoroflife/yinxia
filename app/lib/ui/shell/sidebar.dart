// 桌面壳的左侧导航（§7.1 落地注，2026-12-02）。200px 宽、通到窗口底，
// 右边一条分隔线。和网易云一个路数：图标 + 文字的条目按组排——
//   发现音乐 / 本地音乐
//   我的音乐：我喜欢的 / 最近播放 / 下载
//   歌单：播放列表用列表图标，自建歌单用音乐图标和略小的字号，标题行有「+」
//   设置钉在最下面
// 条目高 36、圆角 8：平时图标和文字都是次级色，悬停浮一层底纹；选中时
// 文字和图标变主色、底色是主色 6%，不加左边那条竖杠（网易云也没有）。
//
// 歌单直接进侧栏是这一版新加的：网易云的歌单就在左边点，不用先开「播放
// 列表」页再点进去。
//
// 网页上没有发现、下载、设置三项（design.md §23.4）：按 pages.dart 的
// kHiddenSections 不出。
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:yinxia/l10n/yx_l10n.dart';

import '../../core/models/playlist.dart';
import '../../features/playlist/providers.dart';
import '../common/views.dart';
import '../playlist/playlists_page.dart';
import '../theme/theme.dart';
import 'pages.dart';
import 'section.dart';

class YxSidebar extends ConsumerWidget {
  const YxSidebar({
    super.key,
    required this.section,
    required this.onSelect,
    required this.selectedPlaylistId,
    required this.onSelectPlaylist,
  });

  final YxSection section;
  final ValueChanged<YxSection> onSelect;
  final String? selectedPlaylistId;
  final ValueChanged<String> onSelectPlaylist;

  Widget _playlistNavItem(Playlist playlist, IconData icon) => _NavItem(
        icon: icon,
        label: playlist.name,
        smallerLabel: true,
        selected: selectedPlaylistId == playlist.id,
        onTap: () => onSelectPlaylist(playlist.id),
      );

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final colors = YxColors.of(context);
    final playlists = ref.watch(playlistsProvider).valueOrNull ?? const [];
    return SizedBox(
      width: YxShell.sidebarWidth,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          // 标题行：和右边顶栏等高，标志对着搜索框那一行。
          SizedBox(
            height: YxShell.topBarHeight,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16),
              child: Row(
                children: [
                  Container(
                    width: 28,
                    height: 28,
                    decoration: BoxDecoration(
                      gradient: colors.primaryGradient,
                      borderRadius: BorderRadius.circular(8),
                      boxShadow: [
                        BoxShadow(
                          color: colors.primary.withValues(alpha: 0.28),
                          blurRadius: 8,
                          offset: const Offset(0, 2),
                        ),
                      ],
                    ),
                    child: const Icon(Icons.music_note,
                        size: 18, color: Colors.white),
                  ),
                  const SizedBox(width: 10),
                  Text(context.tr('音匣'),
                      style: Theme.of(context).textTheme.titleLarge?.copyWith(
                          fontSize: 20, fontWeight: FontWeight.w700)),
                ],
              ),
            ),
          ),
          Expanded(
            child: ListView(
              padding: const EdgeInsets.fromLTRB(12, 4, 12, 12),
              children: [
                if (!kHiddenSections.contains(YxSection.discover))
                  _NavItem(
                    icon: Icons.travel_explore_outlined,
                    selectedIcon: Icons.travel_explore,
                    label: sectionTitle(context, YxSection.discover),
                    selected: section == YxSection.discover,
                    onTap: () => onSelect(YxSection.discover),
                  ),
                _NavItem(
                  icon: Icons.library_music_outlined,
                  selectedIcon: Icons.library_music,
                  label: sectionTitle(context, YxSection.songs),
                  selected: kLocalTabs.contains(section),
                  onTap: () => onSelect(YxSection.songs),
                ),
                if (!kHiddenSections.contains(YxSection.onlineSearch))
                  _NavItem(
                    icon: Icons.manage_search_outlined,
                    selectedIcon: Icons.manage_search_rounded,
                    label: sectionTitle(context, YxSection.onlineSearch),
                    selected: section == YxSection.onlineSearch,
                    onTap: () => onSelect(YxSection.onlineSearch),
                  ),
                _GroupTitle(context.tr('我的音乐')),
                _NavItem(
                  icon: Icons.favorite_outline,
                  selectedIcon: Icons.favorite,
                  label: sectionTitle(context, YxSection.favorites),
                  selected: section == YxSection.favorites,
                  onTap: () => onSelect(YxSection.favorites),
                ),
                _NavItem(
                  icon: Icons.history,
                  label: sectionTitle(context, YxSection.recent),
                  selected: section == YxSection.recent,
                  onTap: () => onSelect(YxSection.recent),
                ),
                if (!kHiddenSections.contains(YxSection.downloads))
                  _NavItem(
                    icon: Icons.download_outlined,
                    selectedIcon: Icons.download,
                    label: sectionTitle(context, YxSection.downloads),
                    selected: section == YxSection.downloads,
                    onTap: () => onSelect(YxSection.downloads),
                  ),
                _GroupTitle(
                  context.tr('歌单'),
                  trailing: IconButton(
                    tooltip: context.tr('新建歌单'),
                    iconSize: 16,
                    padding: EdgeInsets.zero,
                    constraints:
                        const BoxConstraints.tightFor(width: 24, height: 24),
                    icon: const Icon(Icons.add),
                    // 新建 / 重命名 / 删除那套在 playlists_page.dart。
                    onPressed: () => createPlaylistFromUi(context, ref),
                  ),
                ),
                _NavItem(
                  icon: Icons.format_list_bulleted,
                  label: sectionTitle(context, YxSection.playlists),
                  selected: section == YxSection.playlists &&
                      selectedPlaylistId == null,
                  onTap: () => onSelect(YxSection.playlists),
                ),
                for (final p in playlists)
                  // 仅本机歌单换一把小锁（design.md §19.14），tooltip 说明是什么。
                  if (p.localOnly)
                    Tooltip(
                      message: context.tr('仅本机，不同步'),
                      child: _playlistNavItem(p, Icons.phonelink_lock_outlined),
                    )
                  else
                    _playlistNavItem(p, Icons.queue_music_outlined),
              ],
            ),
          ),
          // 扫描进度（§7.4）挂在侧边栏底部，不阻塞浏览。
          const ScanProgressStrip(),
          if (!kHiddenSections.contains(YxSection.settings))
            Padding(
              padding: const EdgeInsets.fromLTRB(12, 4, 12, 12),
              child: _NavItem(
                icon: Icons.settings_outlined,
                selectedIcon: Icons.settings,
                label: sectionTitle(context, YxSection.settings),
                selected: section == YxSection.settings,
                onTap: () => onSelect(YxSection.settings),
              ),
            ),
        ],
      ),
    );
  }
}

/// 一条导航项。
class _NavItem extends StatelessWidget {
  const _NavItem({
    required this.icon,
    this.selectedIcon,
    this.smallerLabel = false,
    required this.label,
    required this.selected,
    required this.onTap,
  });

  final IconData icon;

  /// 选中时换实心图标；不给就一直是 [icon]。
  final IconData? selectedIcon;
  final bool smallerLabel;
  final String label;
  final bool selected;
  final VoidCallback onTap;

  static const height = 36.0;

  @override
  Widget build(BuildContext context) {
    final textTheme = Theme.of(context).textTheme;
    final labelStyle =
        smallerLabel ? textTheme.bodyMedium : textTheme.bodyLarge;
    final colors = YxColors.of(context);
    final fg = selected ? colors.primary : colors.textSecondary;
    return Material(
      color: selected
          ? colors.primary.withValues(alpha: 0.06)
          : Colors.transparent,
      borderRadius: BorderRadius.circular(8),
      child: InkWell(
        borderRadius: BorderRadius.circular(8),
        hoverColor: colors.fill,
        highlightColor: colors.fill,
        onTap: onTap,
        child: SizedBox(
          height: height,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 10),
            child: Row(
              children: [
                Icon(selected ? (selectedIcon ?? icon) : icon,
                    size: 18, color: fg),
                const SizedBox(width: 10),
                Expanded(
                  child: Text(
                    label,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: labelStyle?.copyWith(
                      color: selected ? colors.primary : colors.textSecondary,
                      fontWeight: selected ? FontWeight.w600 : FontWeight.w400,
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// 组标题：12px 三级色，左边留一点缩进。
class _GroupTitle extends StatelessWidget {
  const _GroupTitle(this.title, {this.trailing});

  final String title;
  final Widget? trailing;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Padding(
      padding: const EdgeInsets.fromLTRB(4, 16, 4, 6),
      child: Row(
        children: [
          Expanded(
            child: Text(title,
                style: theme.textTheme.labelMedium
                    ?.copyWith(color: YxColors.of(context).textTertiary)),
          ),
          if (trailing != null) trailing!,
        ],
      ),
    );
  }
}
