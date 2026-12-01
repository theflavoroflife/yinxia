// §7.2 的「歌曲」页：表格式（红心/标题/艺术家/专辑/时长/格式），表头点
// 击排序（同列再点切升降序），顶上搜索框（300ms 防抖），滚动到底自动补页。
// 行尾 ⋯ 菜单「加入歌单」是 M4 组织能力的入口。多选批量操作留后续。
//
// 空状态走 §7.4：一个根目录都没有时给插画 + 「添加音乐文件夹」，点了
// 直接弹系统目录选择框，加完立刻开扫描（进度在侧边栏底部）。
import 'dart:async';

import 'package:flutter/services.dart' show LogicalKeyboardKey;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../../features/library/providers.dart';
import '../../../features/library/data/library_repository.dart';
import '../../../features/playlist/providers.dart';
import '../../../core/models/library.dart';
import '../../../core/models/track.dart';
import '../../../playback/player_providers.dart';
import '../common/actions.dart';
import '../common/search_focus.dart';
import '../common/views.dart';
import '../playlist/add_to_playlist_dialog.dart';
import 'tag_edit_dialog.dart';
import '../theme/theme.dart';
import '../transcode/transcode_dialog.dart';

class SongsPage extends ConsumerStatefulWidget {
  const SongsPage({super.key});

  @override
  ConsumerState<SongsPage> createState() => _SongsPageState();
}

class _SongsPageState extends ConsumerState<SongsPage> {
  final _search = TextEditingController();
  Timer? _debounce;

  @override
  void dispose() {
    _debounce?.cancel();
    _search.dispose();
    super.dispose();
  }

  void _onSearchChanged(String value) {
    // 防抖：用户还在打字时别每次按键都打一轮 FFI 查询。
    _debounce?.cancel();
    _debounce = Timer(const Duration(milliseconds: 300), () {
      ref.read(trackQueryProvider.notifier).setSearch(value);
    });
  }

  @override
  Widget build(BuildContext context) {
    final query = ref.watch(trackQueryProvider);
    final roots = ref.watch(libraryRootsProvider);

    // 库里一个根目录都没有：空状态（§7.4）。
    if (roots.hasValue && roots.requireValue.isEmpty) {
      return const _AddFirstFolderView();
    }

    final narrow = MediaQuery.of(context).size.width < songsTableMinWidth;
    return Column(
      children: [
        _SearchBar(
          controller: _search,
          focusNode: ref.watch(searchFocusProvider),
          onChanged: _onSearchChanged,
          // 窄屏两行式没有列可对齐，表头换成搜索框旁的排序菜单。
          trailing: narrow ? _SortMenu(sort: query.sort) : null,
        ),
        if (!narrow) _TableHeader(sort: query.sort),
        if (query.error != null)
          Expanded(
              child: ErrorView(
            error: query.error!,
            onRetry: () => ref.read(trackQueryProvider.notifier).refresh(),
          ))
        else if (query.items.isEmpty && query.loading)
          const Expanded(child: LoadingView())
        else if (query.items.isEmpty)
          const Expanded(child: _NoMatchView())
        else
          Expanded(
              child:
                  _TrackListView(items: query.items, hasMore: query.hasMore)),
      ],
    );
  }
}

class _SearchBar extends StatelessWidget {
  const _SearchBar({
    required this.controller,
    required this.focusNode,
    required this.onChanged,
    this.trailing,
  });

  final TextEditingController controller;
  final ValueChanged<String> onChanged;
  final Widget? trailing;

  /// 壳的 Ctrl+F 聚焦用（ui/common/search_focus.dart）。
  final FocusNode focusNode;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 8),
      child: Row(
        children: [
          Expanded(
            // Esc（§7.5）清空搜索：只绑在框上——焦点在搜索框里时按键
            // 最先到达这里，弹层不受影响（弹层自己关，够不到这层）。
            child: CallbackShortcuts(
              bindings: {
                const SingleActivator(LogicalKeyboardKey.escape): () {
                  controller.clear();
                  onChanged('');
                },
              },
              child: TextField(
                controller: controller,
                focusNode: focusNode,
                onChanged: onChanged,
                // 核心的 LIKE 不转义 % 和 _（LibraryFilter 注释），搜索框
                // 这里也不拦：把它们当通配符用本来就是合理的搜索姿势。
                decoration: const InputDecoration(
                  prefixIcon: Icon(Icons.search, size: 20),
                  hintText: '搜索标题 / 艺术家 / 专辑',
                ),
              ),
            ),
          ),
          if (trailing != null) ...[const SizedBox(width: 4), trailing!],
        ],
      ),
    );
  }
}

/// 表格（表头 + 一行一档）的最小宽度；更窄用两行式 + 排序菜单。
const songsTableMinWidth = 720.0;

/// 窄屏的排序：和表头同一套 setSort（同字段再选一次切升降序）。
class _SortMenu extends ConsumerWidget {
  const _SortMenu({required this.sort});

  final TrackSort sort;

  static const _labels = {
    TrackSortField.title: '标题',
    TrackSortField.artist: '艺术家',
    TrackSortField.album: '专辑',
    TrackSortField.durationMs: '时长',
  };

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final primary = Theme.of(context).colorScheme.primary;
    return PopupMenuButton<TrackSortField>(
      tooltip: '排序',
      icon: const Icon(Icons.sort),
      onSelected: (f) => ref.read(trackQueryProvider.notifier).setSort(f),
      itemBuilder: (_) => [
        for (final e in _labels.entries)
          PopupMenuItem(
            value: e.key,
            child: Row(
              children: [
                Expanded(child: Text(e.value)),
                if (sort.field == e.key)
                  Icon(
                      sort.descending
                          ? Icons.arrow_downward
                          : Icons.arrow_upward,
                      size: 16,
                      color: primary),
              ],
            ),
          ),
      ],
    );
  }
}

/// 表头。可排序列（标题/艺术家/专辑/时长）带箭头指示当前排序。
class _TableHeader extends ConsumerWidget {
  const _TableHeader({required this.sort});

  final TrackSort sort;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    Widget cell(String label, TrackSortField? field, {int flex = 1}) {
      final theme = Theme.of(context);
      final active = field != null && sort.field == field;
      final arrow = active
          ? Icon(sort.descending ? Icons.arrow_downward : Icons.arrow_upward,
              size: 14, color: theme.colorScheme.primary)
          : null;
      return Expanded(
        flex: flex,
        child: InkWell(
          onTap: field == null
              ? null
              : () => ref.read(trackQueryProvider.notifier).setSort(field),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
            child: Row(
              children: [
                Text(label,
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: active
                          ? theme.colorScheme.primary
                          : theme.textTheme.bodySmall?.color,
                    )),
                if (arrow != null) ...[const SizedBox(width: 4), arrow],
              ],
            ),
          ),
        ),
      );
    }

    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16),
      child: Row(
        children: [
          cell('#', null, flex: 0), // 序号列窄列
          cell('标题', TrackSortField.title, flex: 3),
          cell('艺术家', TrackSortField.artist, flex: 2),
          cell('专辑', TrackSortField.album, flex: 2),
          cell('时长', TrackSortField.durationMs, flex: 0),
          cell('格式', null, flex: 0),
          // 红心列和 ⋯ 菜单列没有表头文字，但占同样的宽度让行对齐。
          const SizedBox(width: 40),
          const SizedBox(width: 40),
        ],
      ),
    );
  }
}

class _TrackListView extends ConsumerStatefulWidget {
  const _TrackListView({required this.items, required this.hasMore});

  final List<Track> items;
  final bool hasMore;

  @override
  ConsumerState<_TrackListView> createState() => _TrackListViewState();
}

class _TrackListViewState extends ConsumerState<_TrackListView> {
  final _scroll = ScrollController();

  @override
  void initState() {
    super.initState();
    _scroll.addListener(_onScroll);
  }

  @override
  void dispose() {
    _scroll.removeListener(_onScroll);
    _scroll.dispose();
    super.dispose();
  }

  void _onScroll() {
    if (_scroll.position.pixels > _scroll.position.maxScrollExtent - 600) {
      // hasMore/loading 在 controller 里再挡一道，这里只管触发。
      ref.read(trackQueryProvider.notifier).loadMore();
    }
  }

  @override
  Widget build(BuildContext context) {
    final wide = MediaQuery.of(context).size.width >= songsTableMinWidth;
    return Scrollbar(
      controller: _scroll,
      child: ListView.builder(
        controller: _scroll,
        itemExtent: wide ? 40 : 56,
        padding: const EdgeInsets.only(bottom: 24),
        itemCount: widget.items.length + (widget.hasMore ? 1 : 0),
        itemBuilder: (context, i) {
          if (i >= widget.items.length) {
            return const SizedBox(
              height: 40,
              child: Center(
                child: Padding(
                  padding: EdgeInsets.all(8),
                  child: SizedBox(
                    width: 16,
                    height: 16,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  ),
                ),
              ),
            );
          }
          return wide
              ? _TrackRow(track: widget.items[i], index: i, view: widget.items)
              : _TrackTile(
                  track: widget.items[i], index: i, view: widget.items);
        },
      ),
    );
  }
}

/// 桌面行：一行一档，列对齐表头（§7.3 行高 40）。红心 + ⋯ 菜单。
/// 点行播放：整个视图顺序入队，从该行开始（§6.3 队列规则）。
class _TrackRow extends ConsumerWidget {
  const _TrackRow(
      {required this.track, required this.index, required this.view});

  final Track track;
  final int index;

  /// 当前视图的曲目列表（点行播放要整体入队）。
  final List<Track> view;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final theme = Theme.of(context);
    Widget cell(String text, {int flex = 1, bool secondary = false}) =>
        Expanded(
          flex: flex,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 8),
            child: Text(
              text,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: secondary
                  ? theme.textTheme.bodySmall
                      ?.copyWith(color: YxColors.of(context).textSecondary)
                  : theme.textTheme.bodySmall,
            ),
          ),
        );
    return InkWell(
      onTap: () => unawaited(playTrackList(ref, view, index)),
      child: Row(
        children: [
          SizedBox(
            width: 40,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 8),
              child: Text('${index + 1}',
                  style: theme.textTheme.bodySmall
                      ?.copyWith(color: YxColors.of(context).textSecondary)),
            ),
          ),
          _HeartCell(track: track),
          cell(track.title, flex: 3),
          cell(track.displayArtist, flex: 2, secondary: true),
          cell(track.album, flex: 2, secondary: true),
          cell(formatDuration(track.durationMs)),
          cell((track.format ?? '').toUpperCase()),
          _RowMenu(track: track),
        ],
      ),
    );
  }
}

/// 窄屏两行式（§7.3 行高 56）。点行播放同上。
class _TrackTile extends ConsumerWidget {
  const _TrackTile(
      {required this.track, required this.index, required this.view});

  final Track track;
  final int index;
  final List<Track> view;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final theme = Theme.of(context);
    return ListTile(
      dense: true,
      title: Text(track.title, maxLines: 1, overflow: TextOverflow.ellipsis),
      subtitle: Text(
        // 没标签的歌艺术家是空的：别留个孤零零的「 · 0:20」。
        [track.displayArtist, formatDuration(track.durationMs)]
            .where((s) => s.isNotEmpty)
            .join(' · '),
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: theme.textTheme.bodySmall
            ?.copyWith(color: YxColors.of(context).textSecondary),
      ),
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          _HeartCell(track: track),
          _RowMenu(track: track),
        ],
      ),
      onTap: () => unawaited(playTrackList(ref, view, index)),
    );
  }
}

/// 红心：点亮 = 收藏，再点取消。favorite.set 幂等，连点无害；这组
/// FFI 不发事件（features/playlist/providers.dart 文件头），改完手动失效。
class _HeartCell extends ConsumerWidget {
  const _HeartCell({required this.track});

  final Track track;

  Future<void> _toggle(WidgetRef ref) async {
    final favored =
        ref.read(favoriteIdsProvider).valueOrNull?.contains(track.id) ?? false;
    await ref.read(playlistRepositoryProvider).setFavorite(track.id, !favored);
    ref.invalidate(favoriteIdsProvider);
    ref.invalidate(favoriteTracksProvider);
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final favored =
        ref.watch(favoriteIdsProvider).valueOrNull?.contains(track.id) ?? false;
    return SizedBox(
      width: 40,
      child: IconButton(
        padding: EdgeInsets.zero,
        icon: favored
            ? Icon(Icons.favorite,
                size: 16, color: YxColors.of(context).primary)
            : const Icon(Icons.favorite_outline, size: 16),
        tooltip: favored ? '取消收藏' : '收藏',
        onPressed: () => _toggle(ref),
      ),
    );
  }
}

/// 行尾 ⋯：「加入歌单」（M4）和「转换格式…」（M6，§6.6 的单文件入口）。
/// 多选批量、右键菜单留后续。
class _RowMenu extends ConsumerWidget {
  const _RowMenu({required this.track});

  final Track track;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    return SizedBox(
      width: 40,
      child: PopupMenuButton<String>(
        icon: const Icon(Icons.more_vert, size: 18),
        tooltip: '更多',
        itemBuilder: (context) => [
          const PopupMenuItem(value: 'playlist', child: Text('加入歌单…')),
          const PopupMenuItem(value: 'tags', child: Text('编辑标签…')),
          if (transcodeAvailable)
            const PopupMenuItem(value: 'transcode', child: Text('转换格式…')),
        ],
        onSelected: (action) async {
          if (action == 'playlist') {
            await showAddToPlaylistDialog(context, ref, track.id);
          } else if (action == 'tags') {
            // FR-1.9：单曲编辑，文件和曲库一起改；改完核心发 library.changed 刷新。
            await showTagEditDialog(context, ref, tracks: [track]);
          } else if (action == 'transcode') {
            // Track.path 是相对 root 的：转码要绝对路径，得对回 root 拼接。
            final roots = ref.read(libraryRootsProvider).valueOrNull ??
                const <LibraryRoot>[];
            await showTranscodeDialog(context,
                inputs: [absoluteTrackPath(track, roots)], title: track.title);
          }
        },
      ),
    );
  }
}

/// §7.4 的首启空状态。
class _AddFirstFolderView extends ConsumerWidget {
  const _AddFirstFolderView();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final theme = Theme.of(context);
    return Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(Icons.library_music_outlined,
              size: 72, color: theme.colorScheme.primary),
          const SizedBox(height: 16),
          Text('曲库还是空的', style: theme.textTheme.titleLarge),
          const SizedBox(height: 8),
          Text(
            '把装音乐的文件夹加进来，扫描之后这里就有内容了。',
            style: theme.textTheme.bodyMedium
                ?.copyWith(color: YxColors.of(context).textSecondary),
          ),
          const SizedBox(height: 24),
          FilledButton.icon(
            // 加目录 + 开扫 + 错误 SnackBar：这里、设置页、壳的 Ctrl+O
            // （§7.5）共用一套（ui/common/actions.dart）。状态不用手动刷：
            // scan.done → library.changed → 各 provider 自动失效。
            onPressed: () => addMusicFolder(context, ref),
            icon: const Icon(Icons.create_new_folder_outlined),
            label: const Text('添加音乐文件夹'),
          ),
        ],
      ),
    );
  }
}

/// 有库但搜索没命中：提示是过滤的结果，别误导用户去「添加文件夹」。
class _NoMatchView extends StatelessWidget {
  const _NoMatchView();

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Center(
      child: Text(
        '没有匹配的曲目',
        style: theme.textTheme.bodyMedium
            ?.copyWith(color: YxColors.of(context).textSecondary),
      ),
    );
  }
}
