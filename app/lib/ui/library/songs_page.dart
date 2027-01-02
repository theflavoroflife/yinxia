// §7.2 的「歌曲」页（宽屏是「音乐库」的「歌曲」标签）：表格式（序号 / 标题
// 带小封面 / 艺术家 / 专辑 / 时长 / 格式 / 红心 / ⋯），表头点击排序（同列再点
// 切升降序），滚动到底自动补页。行和表头是共用的 track_table.dart（2026-12-02
// 起各页的曲目列表同一个样子，design.md §7.3 落地注；窄窗口下那一行自己
// 换紧凑布局，表头不画）。多选和键盘（Ctrl / Shift 单击、↑ / ↓ 挪光标、
// Enter 播放、点空白处取消选中，§7.2 落地注「键盘和多选」）是列表外面
// 包的那层 SelectableTrackList（common/track_selection.dart）。
//
// 搜索框三档：宽屏（≥900）在壳的顶栏里（shell/top_bar.dart），这一页不画；
// 中间档在表头上方；窄屏紧凑行时和排序菜单同一行（没有列可点，排序走菜单）。
// 三档写的是同一个 trackQueryProvider.search。
//
// 空状态走 §7.4：一个根目录都没有时给插画 + 「添加音乐文件夹」，点了
// 直接弹系统目录选择框，加完立刻开扫描（进度在侧边栏底部）。
import 'dart:async';
import 'package:flutter/services.dart' show LogicalKeyboardKey;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:yinxia/l10n/yx_l10n.dart';

import '../../../config/app_config.dart';
import '../../../config/providers.dart' show appConfigProvider;
import '../../../core/models/library.dart' show LibraryRoot;
import '../../../core/models/track.dart';
import '../../../features/library/data/library_repository.dart';
import '../../../features/library/providers.dart';
import '../../../features/webcloud/web_cloud_session.dart';
import '../../../playback/player_providers.dart';
import '../../platform/yx_platform.dart';
import '../common/add_music_folder.dart';
import '../common/persistent_scroll.dart';
import '../common/search_focus.dart';
import '../common/track_cells.dart';
import '../common/track_selection.dart';
import '../common/track_table.dart';
import '../common/views.dart';
import '../theme/theme.dart';

/// 壳的宽屏分界（app_shell.dart）：这么宽开始搜索框在顶栏。
const _shellTopBarWidth = 900.0;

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

    final width = MediaQuery.of(context).size.width;
    final narrow = width < trackTableMinWidth;
    // 宽屏搜索框在壳的顶栏里，这里不再画。
    final ownSearch = width < _shellTopBarWidth;
    return Column(
      children: [
        if (ownSearch)
          _SearchBar(
            controller: _search,
            focusNode: ref.watch(searchFocusProvider),
            onChanged: _onSearchChanged,
            // 窄屏有来源筛选 + 快捷随机按钮 + 排序菜单；中间档（600–900px）放「每日随机」+ 来源下拉。
            trailing: narrow
                ? Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      const SourceFilterDropdown(compact: true),
                      const DailyRandomToggleButton(compact: true),
                      _SortMenu(sort: query.sort),
                    ],
                  )
                : const Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      DailyRandomToggleButton(),
                      SizedBox(width: 8),
                      SourceFilterDropdown(),
                    ],
                  ),
          ),
        if (!narrow)
          TrackTableHeader(
            sort: query.sort,
            onSort: (f) => ref.read(trackQueryProvider.notifier).setSort(f),
            tailLabel: context.tr('格式'),
            tailWidth: _formatWidth,
            actionsWidth: trackActionWidth * 2,
          ),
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
              child: _TrackListView(
            items: query.items,
            hasMore: query.hasMore,
            sort: query.sort,
            isSearching:
                query.filter.search != null && query.filter.search!.isNotEmpty,
          )),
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
                style: Theme.of(context).textTheme.bodyMedium,
                // 核心的 LIKE 不转义 % 和 _（LibraryFilter 注释），搜索框
                // 这里也不拦：把它们当通配符用本来就是合理的搜索姿势。
                decoration: InputDecoration(
                  prefixIcon: const Icon(Icons.search, size: 18),
                  hintText: context.tr('搜索标题 / 艺术家 / 专辑'),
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

/// 「格式」那一列的宽度。
const _formatWidth = 60.0;

/// 曲目来源统计（按固定展示顺序排列）：本机 → Google Drive → NAS → 群晖 NAS → 百度网盘 → 其他。
const _sourceOrder = [
  'local',
  'icloud',
  'gdrive',
  'webdav',
  'synology',
  'baidu'
];

List<({String kind, int count})> _collectSourceCounts(List<LibraryRoot> roots) {
  final map = <String, int>{};
  for (final r in roots) {
    map[r.kind] = (map[r.kind] ?? 0) + r.trackCount;
  }
  final ordered = <({String kind, int count})>[];
  for (final k in _sourceOrder) {
    final c = map.remove(k);
    if (c != null) ordered.add((kind: k, count: c));
  }
  for (final e in map.entries) {
    ordered.add((kind: e.key, count: e.value));
  }
  return ordered;
}

/// 按当前来源筛选（`null`/`''` 全部、`!synology` 排除群晖、或某个 `kind`）
/// 统计与下拉菜单完全一致的曲目数。
int sourceFilterTrackCount(List<LibraryRoot> roots, String? sourceKind) {
  if (sourceKind == null || sourceKind.isEmpty) {
    return roots.fold<int>(0, (sum, r) => sum + r.trackCount);
  }
  if (sourceKind.startsWith('!')) {
    final excluded = sourceKind.substring(1);
    return roots
        .where((r) => r.kind != excluded)
        .fold<int>(0, (sum, r) => sum + r.trackCount);
  }
  return roots
      .where((r) => r.kind == sourceKind)
      .fold<int>(0, (sum, r) => sum + r.trackCount);
}

/// 音乐库来源筛选下拉按钮：紧跟在「每日随机」后面，与「每日随机」胶囊保持同一套尺寸与配色。
/// 默认「全部」；仅在曲库存在 2 种及以上来源时显示。
class SourceFilterDropdown extends ConsumerWidget {
  const SourceFilterDropdown({super.key, this.compact = false});

  final bool compact;

  static String _label(BuildContext context, String? kind) => switch (kind) {
        null || '' => context.tr('全部'),
        '!synology' => context.tr('排除群晖'),
        'local' => context.tr('本机'),
        'gdrive' => 'Google Drive',
        'webdav' => 'NAS',
        'synology' => context.tr('群晖 NAS'),
        'icloud' => 'iCloud Drive',
        'baidu' => context.tr('百度网盘'),
        _ => context.tr('远程音乐源'),
      };

  static IconData _icon(String? kind) => switch (kind) {
        null || '' => Icons.library_music_outlined,
        '!synology' => Icons.bedtime_outlined,
        'local' => Icons.folder_outlined,
        'gdrive' => Icons.cloud_outlined,
        'webdav' => Icons.dns_outlined,
        'synology' => Icons.dns_rounded,
        'icloud' => Icons.cloud_done_outlined,
        'baidu' => Icons.cloud_queue_outlined,
        _ => Icons.storage_outlined,
      };

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final roots =
        ref.watch(libraryRootsProvider).valueOrNull ?? const <LibraryRoot>[];
    final counts = _collectSourceCounts(roots);
    if (counts.length < 2) return const SizedBox.shrink();

    final selected =
        ref.watch(trackQueryProvider.select((s) => s.filter.sourceKind));
    final active = selected != null && selected.isNotEmpty;
    final total = counts.fold<int>(0, (sum, e) => sum + e.count);
    final colors = YxColors.of(context);
    final fg = active ? colors.primary : colors.textSecondary;

    final synologyCount = counts
        .where((e) => e.kind == 'synology')
        .fold<int>(0, (sum, e) => sum + e.count);
    final nonSynologyTypes = counts.where((e) => e.kind != 'synology').length;
    final entries = <(String, int)>[
      ('', total),
      if (synologyCount > 0 && nonSynologyTypes >= 2)
        ('!synology', total - synologyCount),
      for (final e in counts) (e.kind, e.count),
    ];

    return PopupMenuButton<String>(
      tooltip: _label(context, selected),
      position: PopupMenuPosition.under,
      color: colors.menu,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
      onSelected: (value) => ref
          .read(trackQueryProvider.notifier)
          .setSourceKind(value.isEmpty ? null : value),
      itemBuilder: (menuContext) => [
        for (final (kind, count) in entries)
          PopupMenuItem<String>(
            value: kind,
            height: 38,
            child: Row(
              children: [
                Icon(
                  _icon(kind),
                  size: 16,
                  color: (selected ?? '') == kind
                      ? colors.primary
                      : colors.textSecondary,
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    _label(menuContext, kind),
                    style: TextStyle(
                      fontSize: 13,
                      fontWeight: (selected ?? '') == kind
                          ? FontWeight.w600
                          : FontWeight.w400,
                      color: (selected ?? '') == kind
                          ? colors.primary
                          : colors.textPrimary,
                    ),
                  ),
                ),
                const SizedBox(width: 12),
                Text(
                  '$count',
                  style: TextStyle(
                    fontSize: 12,
                    color: colors.textTertiary,
                  ),
                ),
              ],
            ),
          ),
      ],
      child: compact
          ? SizedBox(
              width: 36,
              height: 36,
              child: Center(
                child: Icon(_icon(selected), size: 20, color: fg),
              ),
            )
          : Container(
              height: 28,
              padding: const EdgeInsets.only(left: 10, right: 6),
              decoration: BoxDecoration(
                color: active
                    ? colors.primary.withValues(alpha: 0.12)
                    : Colors.transparent,
                borderRadius: BorderRadius.circular(14),
                border: Border.all(
                  color: active
                      ? colors.primary.withValues(alpha: 0.45)
                      : colors.divider,
                ),
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(_icon(selected), size: 14, color: fg),
                  const SizedBox(width: 4),
                  Text(
                    _label(context, selected),
                    style: TextStyle(
                      fontSize: 12,
                      fontWeight: active ? FontWeight.w600 : FontWeight.w400,
                      color: fg,
                    ),
                  ),
                  const SizedBox(width: 2),
                  Icon(Icons.keyboard_arrow_down_rounded, size: 16, color: fg),
                ],
              ),
            ),
    );
  }
}

/// 「每日随机」切换按钮：按当天 0 点时间戳作为随机种子排列歌曲列表，
/// 宽屏挂在「音乐库」页头曲目数旁，窄屏挂在搜索栏右侧。
class DailyRandomToggleButton extends ConsumerWidget {
  const DailyRandomToggleButton({super.key, this.compact = false});

  final bool compact;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final active = ref.watch(trackQueryProvider.select((s) => s.sort.isRandom));
    final colors = YxColors.of(context);
    final tip = context.tr('按每天 0 点作为随机种子排列歌曲（明天自动换一套顺序）');
    void onTap() =>
        unawaited(ref.read(trackQueryProvider.notifier).toggleDailyRandom());

    if (compact) {
      return IconButton(
        tooltip: active ? context.tr('退出每日随机（恢复默认顺序）') : tip,
        icon: Icon(
          Icons.shuffle,
          size: 20,
          color: active ? colors.primary : colors.textSecondary,
        ),
        onPressed: onTap,
      );
    }

    return Tooltip(
      message: active ? context.tr('当前为今日随机顺序，点击恢复默认顺序') : tip,
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(14),
        child: Container(
          height: 28,
          padding: const EdgeInsets.symmetric(horizontal: 10),
          decoration: BoxDecoration(
            color: active
                ? colors.primary.withValues(alpha: 0.12)
                : Colors.transparent,
            borderRadius: BorderRadius.circular(14),
            border: Border.all(
              color: active
                  ? colors.primary.withValues(alpha: 0.45)
                  : colors.divider,
            ),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                Icons.shuffle,
                size: 14,
                color: active ? colors.primary : colors.textSecondary,
              ),
              const SizedBox(width: 4),
              Text(
                context.tr('每日随机'),
                style: TextStyle(
                  fontSize: 12,
                  fontWeight: active ? FontWeight.w600 : FontWeight.w400,
                  color: active ? colors.primary : colors.textSecondary,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// 窄屏的排序：和表头同一套 setSort（同字段再选一次切升降序）。
class _SortMenu extends ConsumerWidget {
  const _SortMenu({required this.sort});

  final TrackSort sort;

  static const _fields = [
    TrackSortField.random,
    TrackSortField.title,
    TrackSortField.artist,
    TrackSortField.album,
    TrackSortField.durationMs,
  ];

  static String _label(BuildContext context, TrackSortField field) =>
      switch (field) {
        TrackSortField.random => context.tr('每日随机'),
        TrackSortField.title => context.tr('标题'),
        TrackSortField.artist => context.tr('艺术家'),
        TrackSortField.album => context.tr('专辑'),
        TrackSortField.durationMs => context.tr('时长'),
        TrackSortField.addedAt => '',
      };

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final primary = Theme.of(context).colorScheme.primary;
    return PopupMenuButton<TrackSortField>(
      tooltip: context.tr('排序'),
      icon: const Icon(Icons.sort),
      onSelected: (f) => ref.read(trackQueryProvider.notifier).setSort(f),
      itemBuilder: (context) => [
        for (final field in _fields)
          PopupMenuItem(
            value: field,
            child: Row(
              children: [
                Expanded(child: Text(_label(context, field))),
                if (sort.field == field)
                  Icon(
                      field == TrackSortField.random
                          ? Icons.shuffle
                          : (sort.descending
                              ? Icons.arrow_downward
                              : Icons.arrow_upward),
                      size: 16,
                      color: primary),
              ],
            ),
          ),
      ],
    );
  }
}

class _TrackListView extends ConsumerStatefulWidget {
  const _TrackListView({
    required this.items,
    required this.hasMore,
    required this.sort,
    required this.isSearching,
  });

  final List<Track> items;
  final bool hasMore;
  final TrackSort sort;
  final bool isSearching;

  @override
  ConsumerState<_TrackListView> createState() => _TrackListViewState();
}

class _TrackListViewState extends ConsumerState<_TrackListView> {
  final _scroll = ScrollController();
  late AppConfig _config;
  late ScrollPositionKeeper _keeper;

  @override
  void initState() {
    super.initState();
    _config = ref.read(appConfigProvider);
    _keeper = ScrollPositionKeeper(
      controller: _scroll,
      config: _config,
      storageKey: 'songs',
      itemExtent: trackRowExtent,
      onLoadMore: () => ref.read(trackQueryProvider.notifier).loadMore(),
    )
      ..enabled = !widget.isSearching
      ..attach();
    _scroll.addListener(_onScroll);
    _tryRestore();
  }

  void _tryRestore() {
    _keeper.scheduleRestore(
      trackIds: [for (final t in widget.items) t.id],
      hasMore: widget.hasMore,
      fallbackTrackId: _config.lastTrackId,
    );
  }

  @override
  void didUpdateWidget(covariant _TrackListView oldWidget) {
    super.didUpdateWidget(oldWidget);
    _keeper.enabled = !widget.isSearching;
    final sortChanged = oldWidget.sort.field != widget.sort.field ||
        oldWidget.sort.descending != widget.sort.descending ||
        oldWidget.sort.seed != widget.sort.seed;
    if (sortChanged) {
      _keeper.resetToTop();
    } else if (oldWidget.items.length != widget.items.length ||
        oldWidget.hasMore != widget.hasMore ||
        (oldWidget.isSearching && !widget.isSearching)) {
      _tryRestore();
    }
  }

  @override
  void dispose() {
    _scroll.removeListener(_onScroll);
    _keeper.dispose();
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
    return NotificationListener<ScrollNotification>(
      onNotification: _keeper.handleNotification,
      child: Scrollbar(
        controller: _scroll,
        // 多选和键盘（Ctrl / Shift 单击、↑ / ↓ 挪光标、Enter 播放）在这一层。
        child: SelectableTrackList(
          tracks: widget.items,
          onPlay: (i) {
            _keeper.flushNow();
            unawaited(playTrackList(ref, widget.items, i));
          },
          child: ListView.builder(
            controller: _scroll,
            itemExtent: trackRowExtent,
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
              final track = widget.items[i];
              // 窄窗口下这一行自己换成紧凑布局（格式并进小字里）。
              return TrackRow(
                track: track,
                index: i,
                tailText: (track.format ?? '').toUpperCase(),
                tailWidth: _formatWidth,
                actions: [
                  FavoriteButton(trackId: track.id),
                  TrackRowMenu(track: track),
                ],
                // 点行播放：整个视图顺序入队，从该行开始（§6.3 队列规则）。
                onTap: () {
                  _keeper.flushNow();
                  unawaited(playTrackList(ref, widget.items, i));
                },
              );
            },
          ),
        ),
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
    final webCloud = ref.watch(webCloudActionsProvider);
    final webSession =
        webCloud == null ? null : ref.watch(webCloudSessionProvider);

    if (webCloud != null && webSession != null) {
      final busy = webSession.importingLocal ||
          webSession.status == WebCloudStatus.connecting;
      final needsPass = webSession.status == WebCloudStatus.needsPassphrase;
      return Center(
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 24),
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 460),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(Icons.library_music_outlined,
                    size: 72, color: theme.colorScheme.primary),
                const SizedBox(height: 16),
                Text(context.tr('先听本机音乐，或连接 Google Drive'),
                    textAlign: TextAlign.center,
                    style: theme.textTheme.titleLarge),
                const SizedBox(height: 8),
                Text(
                  context.tr(
                    '不需要登录也能直接打开电脑 / 手机里的音频播放（文件不会上传）；'
                    '登录 Google Drive 后即可同步你的云端曲库、收藏和歌单。',
                  ),
                  textAlign: TextAlign.center,
                  style: theme.textTheme.bodyMedium
                      ?.copyWith(color: YxColors.of(context).textSecondary),
                ),
                const SizedBox(height: 24),
                Wrap(
                  spacing: 12,
                  runSpacing: 10,
                  alignment: WrapAlignment.center,
                  children: [
                    FilledButton.icon(
                      onPressed: busy
                          ? null
                          : () => webCloud.openSignInDialog(context),
                      icon: webSession.status == WebCloudStatus.connecting
                          ? const SizedBox(
                              width: 16,
                              height: 16,
                              child: CircularProgressIndicator(strokeWidth: 2),
                            )
                          : Icon(
                              needsPass
                                  ? Icons.lock_open_outlined
                                  : Icons.cloud_outlined,
                              size: 18,
                            ),
                      label: Text(
                        webSession.status == WebCloudStatus.connecting
                            ? context.tr('正在连接 Google Drive…')
                            : (needsPass
                                ? context.tr('输入同步口令')
                                : context.tr('登录 Google Drive')),
                      ),
                    ),
                    OutlinedButton.icon(
                      onPressed: busy
                          ? null
                          : () async {
                              final messenger =
                                  ScaffoldMessenger.maybeOf(context);
                              final added = await webCloud.pickLocalFolder();
                              if (added > 0) {
                                messenger?.showSnackBar(
                                  SnackBar(
                                      content: Text(yxTr('已导入 {count} 首本地音乐',
                                          {'count': added}))),
                                );
                              }
                            },
                      icon: const Icon(Icons.folder_open_outlined, size: 18),
                      label: Text(context.tr('打开本地文件夹')),
                    ),
                    OutlinedButton.icon(
                      onPressed: busy
                          ? null
                          : () async {
                              final messenger =
                                  ScaffoldMessenger.maybeOf(context);
                              final added = await webCloud.pickLocalFiles();
                              if (added > 0) {
                                messenger?.showSnackBar(
                                  SnackBar(
                                      content: Text(yxTr('已导入 {count} 首本地音乐',
                                          {'count': added}))),
                                );
                              }
                            },
                      icon: const Icon(Icons.audio_file_outlined, size: 18),
                      label: Text(context.tr('选择音频文件')),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ),
      );
    }

    return Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(Icons.library_music_outlined,
              size: 72, color: theme.colorScheme.primary),
          const SizedBox(height: 16),
          Text(context.tr('曲库还是空的'), style: theme.textTheme.titleLarge),
          const SizedBox(height: 8),
          Text(
            // iOS 是从「文件」App 选文件夹、复制进来（design.md §20.5）；电脑网页服务
            // 模式没有添加文件夹这回事（design.md §23.4），歌在电脑上加。
            YxPlatform.isIOS
                ? context.tr('从「文件」App 选一个装音乐的文件夹，音匣会把里面的歌复制进来；扫描之后这里就有内容了。')
                : musicFolderAddingSupported
                    ? context.tr('把装音乐的文件夹加进来，扫描之后这里就有内容了。')
                    : context
                        .tr('电脑上的音匣里还没有歌曲。在电脑上的音匣里把装音乐的文件夹加进来，扫描之后这里就有内容了。'),
            textAlign: TextAlign.center,
            style: theme.textTheme.bodyMedium
                ?.copyWith(color: YxColors.of(context).textSecondary),
          ),
          const SizedBox(height: 24),
          // 电脑网页服务模式下不出这个按钮（design.md §23.4）。
          if (musicFolderAddingSupported)
            FilledButton.icon(
              // 加目录 + 开扫 + 错误 SnackBar：这里、设置页、壳的 Ctrl+O
              // （§7.5）共用一套（ui/common/actions.dart）。状态不用手动刷：
              // scan.done → library.changed → 各 provider 自动失效。
              onPressed: () => addMusicFolder(context, ref),
              icon: const Icon(Icons.create_new_folder_outlined),
              label: Text(addMusicFolderLabel),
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
        context.tr('没有匹配的曲目'),
        style: theme.textTheme.bodyMedium
            ?.copyWith(color: YxColors.of(context).textSecondary),
      ),
    );
  }
}
