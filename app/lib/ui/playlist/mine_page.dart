// design.md §7.1 落地注「手机端重排」：手机端的「我的」页。照网易云手机端的结构
// ——顶上一行圆底图标入口，下面直接列歌单，整页一起滚动。
//   · 入口四个：我喜欢的 / 最近播放 / 下载 / 设置，点了进二级页。路由由壳推
//     （[onOpenSection]）：内容页自己是壳的内嵌分区，没有 Scaffold。四项和
//     重排前的落地列表一一对应，没有增减。网页上没有「下载」（下载页不进网页；
//     设置页网页上是一份小的——design.md §23.4），按 shell/pages.dart 的
//     kHiddenSections 不出。
//   · 歌单：「创建的歌单 (N)」标题行，右边的「+」新建；下面每行是封面 + 名字 +
//     首数（PlaylistTile，和「播放列表」页是同一个），点进详情。
// 手机上的歌单列表只在这一页：底部 Tab 是 发现 / 音乐库 / 我的（2026-12-10 用户
// 同意把列同一批歌单的「播放列表」Tab 并进来，§13.1），「播放列表」总览页
// （playlists_page.dart）只剩桌面侧栏在用。
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:yinxia/l10n/yx_l10n.dart';

import '../../features/playlist/providers.dart';
import '../common/views.dart';
import '../shell/pages.dart';
import '../shell/section.dart';
import '../theme/theme.dart';
import 'playlists_page.dart';

class MinePage extends ConsumerWidget {
  const MinePage({super.key, required this.onOpenSection});

  /// 点了哪个入口。壳拿它去推二级页。
  final ValueChanged<YxSection> onOpenSection;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final playlists = ref.watch(playlistsProvider);
    void create() => createPlaylistFromUi(context, ref);
    return CustomScrollView(
      slivers: [
        SliverToBoxAdapter(child: _EntryRow(onOpen: onOpenSection)),
        // 歌单没加载出来时入口照样在，只有下面这一段换成加载 / 出错。
        ...playlists.when(
          loading: () => const [
            SliverFillRemaining(hasScrollBody: false, child: LoadingView()),
          ],
          error: (e, _) => [
            SliverFillRemaining(
              hasScrollBody: false,
              child: ErrorView(
                  error: e, onRetry: () => ref.invalidate(playlistsProvider)),
            ),
          ],
          data: (items) => [
            SliverToBoxAdapter(
              child: _PlaylistHeader(count: items.length, onCreate: create),
            ),
            if (items.isEmpty)
              SliverToBoxAdapter(child: _EmptyPlaylists(onCreate: create))
            else
              SliverFixedExtentList(
                itemExtent: PlaylistTile.tileExtent,
                delegate: SliverChildBuilderDelegate(
                  (context, i) => PlaylistTile(playlist: items[i]),
                  childCount: items.length,
                ),
              ),
          ],
        ),
        const SliverToBoxAdapter(child: SizedBox(height: 24)),
      ],
    );
  }
}

/// 入口那一行：一张卡片，四个入口平分宽度。网易云手机端这里是可横向滚动的
/// 一排（它的入口多）；这里固定四个，不用滚。
class _EntryRow extends StatelessWidget {
  const _EntryRow({required this.onOpen});

  final ValueChanged<YxSection> onOpen;

  @override
  Widget build(BuildContext context) {
    final colors = YxColors.of(context);
    Widget entry(IconData icon, Color tint, YxSection section) => Expanded(
          child: _Entry(
            icon: icon,
            tint: tint,
            label: sectionTitle(context, section),
            onTap: () => onOpen(section),
          ),
        );
    return Card(
      margin: const EdgeInsets.fromLTRB(16, 4, 16, 12),
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 16),
        child: Row(
          children: [
            entry(Icons.favorite, colors.primary, YxSection.favorites),
            entry(Icons.history, YxEntryTints.recent, YxSection.recent),
            if (!kHiddenSections.contains(YxSection.onlineSearch))
              entry(Icons.manage_search_rounded, colors.primary,
                  YxSection.onlineSearch),
            // 这个平台上没有的分区不出（网页上没有下载页，design.md §23.4）。
            if (!kHiddenSections.contains(YxSection.downloads))
              entry(Icons.download, YxEntryTints.download, YxSection.downloads),
            if (!kHiddenSections.contains(YxSection.settings))
              entry(Icons.settings, YxEntryTints.settings, YxSection.settings),
          ],
        ),
      ),
    );
  }
}

/// 一个入口：圆底图标 + 底下的名字，整列都能点。
class _Entry extends StatelessWidget {
  const _Entry({
    required this.icon,
    required this.tint,
    required this.label,
    required this.onTap,
  });

  final IconData icon;
  final Color tint;
  final String label;
  final VoidCallback onTap;

  static const iconSize = 52.0;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = YxColors.of(context);
    return InkWell(
      borderRadius: const BorderRadius.all(YxRadii.button),
      onTap: onTap,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Container(
            width: iconSize,
            height: iconSize,
            decoration: BoxDecoration(shape: BoxShape.circle, color: tint),
            child: Icon(icon, size: 26, color: colors.onPrimary),
          ),
          const SizedBox(height: 8),
          Text(
            label,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: theme.textTheme.labelMedium
                ?.copyWith(color: colors.textSecondary),
          ),
        ],
      ),
    );
  }
}

/// 「创建的歌单 (N)」+ 右边的「+」。
class _PlaylistHeader extends StatelessWidget {
  const _PlaylistHeader({required this.count, required this.onCreate});

  final int count;
  final VoidCallback onCreate;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Padding(
      padding: const EdgeInsets.fromLTRB(20, 4, 8, 0),
      child: Row(
        children: [
          Text(context.tr('创建的歌单'), style: theme.textTheme.titleMedium),
          const SizedBox(width: 6),
          Text('($count)',
              style: theme.textTheme.bodyMedium
                  ?.copyWith(color: YxColors.of(context).textSecondary)),
          const Spacer(),
          IconButton(
            tooltip: context.tr('新建歌单'),
            icon: const Icon(Icons.add),
            onPressed: onCreate,
          ),
        ],
      ),
    );
  }
}

/// 一个歌单都没有：一句话，点整行也是新建。
class _EmptyPlaylists extends StatelessWidget {
  const _EmptyPlaylists({required this.onCreate});

  final VoidCallback onCreate;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return ListTile(
      leading:
          Icon(Icons.queue_music, color: YxColors.of(context).textTertiary),
      title: Text(context.tr('还没有歌单'), style: theme.textTheme.bodyLarge),
      subtitle: Text(context.tr('点右边的 + 新建一个'),
          style: theme.textTheme.bodySmall
              ?.copyWith(color: YxColors.of(context).textSecondary)),
      onTap: onCreate,
    );
  }
}
