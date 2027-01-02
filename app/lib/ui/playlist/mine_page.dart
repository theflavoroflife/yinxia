// design.md §7.1 落地注「手机端重排」：手机端的「我的」页。
// 遵循 Apple HIG 的层级与清晰原则（apple-design 审校）：
//   · 顶部「我喜欢的」主卡片：置顶突出最常用的红心列表，显示实时首数，右侧提供
//     一键播放（44×44 pt 触控热区）；点卡片其余区域进入二级列表页。
//   · 中间轻量工具行：最近播放 / 下载 / 设置（三个等权圆底图标，按 kHiddenSections 显隐）。
//   · 下方歌单列表：「创建的歌单 (N)」+ 右侧「+」新建，下面直接列歌单。
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:yinxia/l10n/yx_l10n.dart';

import '../../features/playlist/online_favorites.dart';
import '../../features/playlist/providers.dart';
import '../../playback/player_providers.dart';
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
        SliverToBoxAdapter(
          child: _FavoritesHeroCard(
            onOpen: () => onOpenSection(YxSection.favorites),
          ),
        ),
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

/// 顶部「我喜欢的」主卡片：圆角红底心形方块 + 标题（17pt Headline）+ 实时首数
/// （13pt Footnote）+ 右侧一键播放按钮（44×44pt 触控热区）。
class _FavoritesHeroCard extends ConsumerWidget {
  const _FavoritesHeroCard({required this.onOpen});

  final VoidCallback onOpen;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final colors = YxColors.of(context);
    final favorites = ref.watch(favoriteTracksProvider).valueOrNull;
    final onlineFavs = ref.watch(onlineFavoritesProvider);
    final count =
        favorites == null ? null : favorites.length + onlineFavs.length;
    final canPlay = favorites != null && favorites.isNotEmpty;

    return Card(
      margin: const EdgeInsets.fromLTRB(16, 8, 16, 10),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(16),
      ),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onOpen,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(12, 12, 8, 12),
          child: Row(
            children: [
              Container(
                width: 52,
                height: 52,
                decoration: BoxDecoration(
                  color: colors.primary,
                  borderRadius: BorderRadius.circular(10),
                ),
                child: Icon(
                  Icons.favorite_rounded,
                  size: 26,
                  color: colors.onPrimary,
                ),
              ),
              const SizedBox(width: 14),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      sectionTitle(context, YxSection.favorites),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 17,
                        fontWeight: FontWeight.w600,
                        color: colors.textPrimary,
                        height: 22 / 17,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      count == null
                          ? ''
                          : context.tr('{count} 首', {'count': count}),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 13,
                        color: colors.textSecondary,
                        height: 18 / 13,
                      ),
                    ),
                  ],
                ),
              ),
              IconButton(
                tooltip: context.tr('播放'),
                constraints: const BoxConstraints(minWidth: 44, minHeight: 44),
                onPressed: canPlay
                    ? () => ref
                        .read(playerServiceProvider)
                        .playQueue([for (final t in favorites) t.id])
                    : null,
                icon: Container(
                  width: 34,
                  height: 34,
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    color: canPlay
                        ? colors.primary.withValues(alpha: 0.12)
                        : colors.divider.withValues(alpha: 0.4),
                  ),
                  child: Icon(
                    Icons.play_arrow_rounded,
                    size: 22,
                    color: canPlay ? colors.primary : colors.textTertiary,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// 轻量工具入口行：最近播放 / 下载 / 设置（把视觉重心让给顶部的「我喜欢的」主卡片）。
class _EntryRow extends StatelessWidget {
  const _EntryRow({required this.onOpen});

  final ValueChanged<YxSection> onOpen;

  @override
  Widget build(BuildContext context) {
    Widget entry(IconData icon, Color tint, YxSection section) => Expanded(
          child: _Entry(
            icon: icon,
            tint: tint,
            label: sectionTitle(context, section),
            onTap: () => onOpen(section),
          ),
        );
    return Card(
      margin: const EdgeInsets.fromLTRB(16, 0, 16, 12),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(14),
      ),
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 12),
        child: Row(
          children: [
            entry(Icons.history, YxEntryTints.recent, YxSection.recent),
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

/// 一个入口：圆底图标（44×44pt 满足 Apple HIG 触控尺寸）+ 底下的名字，整列都能点。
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

  static const iconSize = 44.0;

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
            child: Icon(icon, size: 22, color: colors.onPrimary),
          ),
          const SizedBox(height: 6),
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
