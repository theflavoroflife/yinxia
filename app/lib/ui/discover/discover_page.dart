// §7.2 的「发现」页：搜索框 + 风格标签 + 结果列表（§13.2 的 SourceTrack
// 渲染规则：许可必须展示、下载按钮按 canDownload 置灰）。
//
// 三个有意为之的缺口：
//   · 试听按钮是占位——流交给 media_kit 是 M3 的事，先把按钮摆出来灰着；
//   · 「查看来源」点开是系统浏览器（`openSourcePage`：有原生端的平台走
//     DesktopHost.openUrl，其余退回 Process.run，和转码对话框的「打开输出
//     目录」同一个套路）；
//   · 下载不弹窗：resolveDownload → enqueue → snackbar，进度都在下载页。
import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart' show LogicalKeyboardKey;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:yinxia/l10n/yx_l10n.dart';

import '../../config/providers.dart';
import '../../core/models/download.dart';
import '../../features/discover/data/aggregate_source.dart';
import '../../features/discover/data/discover_charts.dart';
import '../../features/discover/data/jamendo_source.dart';
import '../../features/discover/data/music_source.dart';
import '../../features/discover/providers.dart';
import '../../features/downloads/providers.dart';
import '../../platform/android_storage.dart';
import '../../platform/desktop_host.dart' show desktopHostProvider;
import '../../platform/yx_platform.dart';
import '../../playback/player_providers.dart';
import '../../playback/player_service.dart' show StreamPreviewMeta;
import '../common/search_focus.dart';
import '../common/views.dart';
import '../theme/theme.dart';
import 'chart_detail_page.dart';

class DiscoverPage extends ConsumerStatefulWidget {
  const DiscoverPage({super.key});

  @override
  ConsumerState<DiscoverPage> createState() => _DiscoverPageState();
}

class _DiscoverPageState extends ConsumerState<DiscoverPage> {
  final _search = TextEditingController();
  Timer? _debounce;
  int _tab = 0; // 0 = 精选推荐，1 = 开放曲库
  DiscoverChart? _openChart;
  bool _openDaily = false;
  SourceTrack? _openCollection;

  @override
  void dispose() {
    _debounce?.cancel();
    _search.dispose();
    super.dispose();
  }

  void _onSearchChanged(String value) {
    // 防抖同歌曲页：用户还在打字时别每次按键都打一轮 HTTP。
    _debounce?.cancel();
    _debounce = Timer(const Duration(milliseconds: 300), () {
      ref.read(discoverQueryProvider.notifier).setSearch(value);
    });
  }

  @override
  Widget build(BuildContext context) {
    // 内嵌展示详情页：保持左侧边栏与底部播放栏始终可见，不盖满整个窗口。
    if (_openDaily) {
      return DailyRecommendPage(
        onBack: () => setState(() => _openDaily = false),
      );
    }
    if (_openChart case final chart?) {
      return ChartDetailPage(
        chart: chart,
        onBack: () => setState(() => _openChart = null),
      );
    }
    if (_openCollection case final item?) {
      return _CollectionPage(
        item: item,
        onBack: () => setState(() => _openCollection = null),
      );
    }

    final source = ref.watch(musicSourceProvider);

    // 没有可用曲源（Jamendo 没配 clientId、其余都关了）：整块不展示（§6.4
    // 的 unconfigured 决策），给一段怎么配的指引而不是等搜索报错。
    if ((source is AggregateSource && source.isEmpty) ||
        (source is JamendoSource && !source.configured)) {
      return const _UnconfiguredView();
    }

    final query = ref.watch(discoverQueryProvider);
    final colors = YxColors.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(8, 2, 16, 0),
          child: Row(
            children: [
              _DiscoverSubTab(
                label: context.tr('精选推荐'),
                selected: _tab == 0,
                onTap: () => setState(() => _tab = 0),
              ),
              _DiscoverSubTab(
                label: context.tr('开放曲库'),
                selected: _tab == 1,
                onTap: () => setState(() => _tab = 1),
              ),
            ],
          ),
        ),
        Divider(height: 1, color: colors.divider.withValues(alpha: 0.55)),
        if (_tab == 0)
          Expanded(
            child: _RecommendList(
              onOpenDaily: () => setState(() => _openDaily = true),
              onOpenChart: (chart) => setState(() => _openChart = chart),
            ),
          )
        else ...[
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 12, 16, 8),
            // Esc 清空 + 壳的 Ctrl+F 聚焦（ui/common/search_focus.dart），
            // 同歌曲页的搜索框。
            child: CallbackShortcuts(
              bindings: {
                const SingleActivator(LogicalKeyboardKey.escape): () {
                  _search.clear();
                  _onSearchChanged('');
                },
              },
              child: TextField(
                controller: _search,
                focusNode: ref.watch(searchFocusProvider),
                onChanged: _onSearchChanged,
                decoration: InputDecoration(
                  prefixIcon: const Icon(Icons.search, size: 20),
                  hintText: context
                      .tr('搜索开放曲库（{source}）', {'source': source.displayName}),
                ),
              ),
            ),
          ),
          _TagChips(
              tag: query.tag,
              onSelected: (tag) {
                // 换标签 = 退出搜索：搜索框里的字也清掉，两边别各说各话。
                _search.clear();
                ref.read(discoverQueryProvider.notifier).setTag(tag);
              }),
          Expanded(
            child: _Body(
              query: query,
              onOpenCollection: (item) =>
                  setState(() => _openCollection = item),
            ),
          ),
        ],
      ],
    );
  }
}

/// 发现页轻页签（与「音乐库」子标签同一套底部短线风格）。
class _DiscoverSubTab extends StatelessWidget {
  const _DiscoverSubTab({
    required this.label,
    required this.selected,
    required this.onTap,
  });

  final String label;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final colors = YxColors.of(context);
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(8),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(12, 10, 12, 8),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              label,
              style: TextStyle(
                fontSize: 14,
                fontWeight: selected ? FontWeight.w600 : FontWeight.w400,
                color: selected ? colors.textPrimary : colors.textSecondary,
              ),
            ),
            const SizedBox(height: 5),
            AnimatedContainer(
              duration: const Duration(milliseconds: 160),
              width: selected ? 20 : 0,
              height: 2.5,
              decoration: BoxDecoration(
                color: colors.primary,
                borderRadius: BorderRadius.circular(2),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// 「精选推荐」极简列表：圆角分组卡片 + 标题/说明 + 右箭头（无大色块、无多余装饰图标）。
class _RecommendList extends StatelessWidget {
  const _RecommendList({
    required this.onOpenDaily,
    required this.onOpenChart,
  });

  final VoidCallback onOpenDaily;
  final ValueChanged<DiscoverChart> onOpenChart;

  @override
  Widget build(BuildContext context) {
    final colors = YxColors.of(context);
    final rows = <(String title, String subtitle, VoidCallback onTap)>[
      (context.tr('每日推荐'), context.tr('基于你的口味每日换新'), onOpenDaily),
      for (final chart in kDiscoverCharts)
        (
          discoverChartTitle(context, chart.id),
          discoverChartSubtitle(context, chart.id),
          () => onOpenChart(chart),
        ),
    ];

    return ListView(
      padding: const EdgeInsets.fromLTRB(16, 16, 16, 24),
      children: [
        Align(
          alignment: Alignment.topCenter,
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 880),
            child: Card(
              margin: EdgeInsets.zero,
              clipBehavior: Clip.antiAlias,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  for (var i = 0; i < rows.length; i++) ...[
                    if (i > 0)
                      Divider(
                        height: 1,
                        indent: 16,
                        endIndent: 16,
                        color: colors.divider.withValues(alpha: 0.65),
                      ),
                    ListTile(
                      contentPadding: const EdgeInsets.symmetric(
                        horizontal: 18,
                        vertical: 6,
                      ),
                      title: Text(
                        rows[i].$1,
                        style: const TextStyle(
                          fontSize: 15,
                          fontWeight: FontWeight.w500,
                        ),
                      ),
                      subtitle: Padding(
                        padding: const EdgeInsets.only(top: 2),
                        child: Text(
                          rows[i].$2,
                          style: TextStyle(
                            fontSize: 12.5,
                            color: colors.textSecondary,
                          ),
                        ),
                      ),
                      trailing: Icon(
                        Icons.chevron_right_rounded,
                        color: colors.textTertiary,
                      ),
                      onTap: rows[i].$3,
                    ),
                  ],
                ],
              ),
            ),
          ),
        ),
      ],
    );
  }
}

/// 风格标签条（§7.2）。横向滚动，含「推荐」这一项（tag = null）。
class _TagChips extends StatelessWidget {
  const _TagChips({required this.tag, required this.onSelected});

  final String? tag;
  final ValueChanged<String?> onSelected;

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      height: 44,
      child: ListView(
        scrollDirection: Axis.horizontal,
        padding: const EdgeInsets.symmetric(horizontal: 16),
        children: [
          _chip(context, null, context.tr('推荐')),
          for (final (value, label) in kDiscoverTags)
            _chip(context, value, _discoverTagLabel(context, value, label)),
        ],
      ),
    );
  }

  Widget _chip(BuildContext context, String? value, String label) {
    final theme = Theme.of(context);
    final colors = YxColors.of(context);
    final selected = tag == value;
    return Padding(
      padding: const EdgeInsets.only(right: 8),
      // 描边的药丸（网易云的标签）：选中时描边和字变主色、底是主色 8%。
      child: ChoiceChip(
        label: Text(label),
        selected: selected,
        onSelected: (_) => onSelected(value),
        backgroundColor: Colors.transparent,
        selectedColor: colors.primary.withValues(alpha: 0.08),
        labelStyle: theme.textTheme.labelMedium?.copyWith(
          color: selected ? colors.primary : colors.textSecondary,
          fontWeight: selected ? FontWeight.w600 : FontWeight.w400,
        ),
        side: BorderSide(
            color: selected
                ? colors.primary.withValues(alpha: 0.5)
                : colors.divider),
        shape: const StadiumBorder(),
      ),
    );
  }
}

String _discoverTagLabel(BuildContext context, String value, String fallback) =>
    switch (value) {
      'electronic' => context.tr('电子'),
      'rock' => context.tr('摇滚'),
      'pop' => context.tr('流行'),
      'jazz' => context.tr('爵士'),
      'classical' => context.tr('古典'),
      'hiphop' => context.tr('嘻哈'),
      'folk' => context.tr('民谣'),
      'soundtrack' => context.tr('原声'),
      _ => fallback,
    };

/// 结果区三态。错误态给曲源错误码的降级文案（§6.4：network → 曲源暂不
/// 可用、quota → 今日额度用尽）——本地库功能不受影响这话不用说两遍，
/// 重试按钮够了。
class _Body extends ConsumerWidget {
  const _Body({required this.query, required this.onOpenCollection});

  final DiscoverQueryState query;
  final ValueChanged<SourceTrack> onOpenCollection;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    if (query.error != null) {
      return ErrorView(
        error: query.error!,
        onRetry: () => ref.read(discoverQueryProvider.notifier).refresh(),
      );
    }
    if (query.items.isEmpty && query.loading) return const LoadingView();
    if (query.items.isEmpty) {
      final theme = Theme.of(context);
      return Center(
        child: Text(
          query.query.isEmpty ? context.tr('这一版没有内容') : context.tr('没有匹配的曲目'),
          style: theme.textTheme.bodyMedium
              ?.copyWith(color: YxColors.of(context).textSecondary),
        ),
      );
    }
    return Column(
      children: [
        if (query.failedSources.isNotEmpty)
          // 聚合里有源挂了：其余源的结果照常给，这里说一句（FR-2.6）。
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 4),
            child: Row(
              children: [
                Icon(Icons.cloud_off_outlined,
                    size: 16, color: YxColors.of(context).textSecondary),
                const SizedBox(width: 6),
                Expanded(
                  child: Text(
                    context.tr('{sources} 暂不可用，只显示其他曲源的结果',
                        {'sources': query.failedSources.join(context.tr('、'))}),
                    style: Theme.of(context)
                        .textTheme
                        .bodySmall
                        ?.copyWith(color: YxColors.of(context).textSecondary),
                  ),
                ),
              ],
            ),
          ),
        Expanded(child: _list(ref)),
      ],
    );
  }

  Widget _list(WidgetRef ref) {
    return ListView.builder(
      padding: const EdgeInsets.only(bottom: 24),
      itemCount: query.items.length + (query.hasMore ? 1 : 0),
      itemBuilder: (context, i) {
        if (i >= query.items.length) {
          // 触底加载由这一行露头驱动，别等滚动监听。
          WidgetsBinding.instance.addPostFrameCallback(
              (_) => ref.read(discoverQueryProvider.notifier).loadMore());
          return const SizedBox(
            height: 48,
            child: Center(
              child: SizedBox(
                width: 18,
                height: 18,
                child: CircularProgressIndicator(strokeWidth: 2),
              ),
            ),
          );
        }
        final track = query.items[i];
        return track.isCollection
            ? _CollectionRow(item: track, onOpen: onOpenCollection)
            : _ResultRow(track: track);
      },
    );
  }
}

/// 多源时给每行标上出处（单源时不标——满屏同一个名字是噪音）。
String? _sourceLabel(WidgetRef ref, SourceTrack track) {
  final source = ref.watch(musicSourceProvider);
  if (source is! AggregateSource || source.sources.length < 2) return null;
  for (final s in source.sources) {
    if (s.id == track.sourceId) return s.displayName;
  }
  return null;
}

/// 「一组曲目」的结果行（Internet Archive 的 item，[SourceTrack.isCollection]）：
/// 点开进 [_CollectionPage] 再拉逐首。
class _CollectionRow extends ConsumerWidget {
  const _CollectionRow({required this.item, required this.onOpen});

  final SourceTrack item;
  final ValueChanged<SourceTrack> onOpen;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final theme = Theme.of(context);
    final origin = _sourceLabel(ref, item);
    return ListTile(
      leading: _Cover(url: item.coverUrl),
      title: Text(item.title, maxLines: 1, overflow: TextOverflow.ellipsis),
      subtitle: Text(
        [
          if (item.artist.isNotEmpty) item.artist,
          context.tr('专辑'),
          if (item.licenseShort != null) item.licenseShort!,
          if (origin != null) origin,
        ].join(' · '),
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: theme.textTheme.bodySmall
            ?.copyWith(color: YxColors.of(context).textSecondary),
      ),
      trailing: const Icon(Icons.chevron_right),
      onTap: () => onOpen(item),
    );
  }
}

/// 一个 item 的逐首列表 +「全部下载」。拉清单走 tracksOf（源里有 24h
/// 缓存，来回点开不重复请求）。
class _CollectionPage extends ConsumerStatefulWidget {
  const _CollectionPage({required this.item, this.onBack});

  final SourceTrack item;
  final VoidCallback? onBack;

  @override
  ConsumerState<_CollectionPage> createState() => _CollectionPageState();
}

class _CollectionPageState extends ConsumerState<_CollectionPage> {
  late Future<List<SourceTrack>> _tracks = _load();

  Future<List<SourceTrack>> _load() =>
      ref.read(musicSourceProvider).tracksOf(widget.item);

  @override
  Widget build(BuildContext context) {
    final item = widget.item;
    return Scaffold(
      appBar: AppBar(
        leading:
            widget.onBack != null ? BackButton(onPressed: widget.onBack) : null,
        title: Text(item.title, maxLines: 1, overflow: TextOverflow.ellipsis),
        actions: [
          if (item.pageUrl != null)
            IconButton(
              icon: const Icon(Icons.open_in_new),
              tooltip: context.tr('查看来源'),
              onPressed: () => openSourcePage(context, ref, item.pageUrl!),
            ),
        ],
      ),
      body: FutureBuilder<List<SourceTrack>>(
        future: _tracks,
        builder: (context, snap) {
          if (snap.hasError) {
            return ErrorView(
              error: snap.error is SourceException
                  ? sourceErrorText(snap.error! as SourceException)
                  : snap.error!,
              onRetry: () => setState(() => _tracks = _load()),
            );
          }
          if (!snap.hasData) return const LoadingView();
          final tracks = snap.data!;
          if (tracks.isEmpty) {
            return Center(
              child: Text(context.tr('这个条目里没有能播放的音频'),
                  style: TextStyle(color: YxColors.of(context).textSecondary)),
            );
          }
          final downloadable = [
            for (final t in tracks)
              if (t.canDownload) t,
          ];
          return ListView(
            padding: const EdgeInsets.only(bottom: 24),
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 12, 16, 4),
                child: Row(
                  children: [
                    Expanded(
                      child: Text(
                        [
                          if (item.artist.isNotEmpty) item.artist,
                          context.tr('{n} 首', {'n': tracks.length}),
                          if (item.licenseShort != null) item.licenseShort!,
                        ].join(' · '),
                        style: TextStyle(
                            color: YxColors.of(context).textSecondary),
                      ),
                    ),
                    FilledButton.icon(
                      onPressed: downloadable.isEmpty
                          ? null
                          : () => enqueueSourceDownloads(
                              context, ref, downloadable),
                      icon: const Icon(Icons.download, size: 18),
                      label: Text(context.tr('全部下载')),
                    ),
                  ],
                ),
              ),
              for (final t in tracks) _ResultRow(track: t),
            ],
          );
        },
      ),
    );
  }
}

/// 一条结果：封面缩略图 + 标题/艺术家/专辑 + 许可徽标 + 试听/下载。
class _ResultRow extends ConsumerWidget {
  const _ResultRow({required this.track});

  final SourceTrack track;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final theme = Theme.of(context);
    final origin = _sourceLabel(ref, track);
    void playTrack() => unawaited(
          ref.read(playerServiceProvider).playStream(
                track.streamUrl,
                meta: StreamPreviewMeta(
                  title: track.title,
                  artist: track.artist,
                  album: track.album,
                  coverUrl: track.coverUrl ?? '',
                  durationMs: track.durationMs,
                ),
              ),
        );
    return ListTile(
      onTap: playTrack,
      leading: _Cover(url: track.coverUrl),
      title: Text(track.title, maxLines: 1, overflow: TextOverflow.ellipsis),
      subtitle: Text(
        [
          if (track.artist.isNotEmpty) track.artist,
          if (track.album.isNotEmpty) track.album,
          if (track.durationMs > 0) formatDuration(track.durationMs),
          if (track.licenseShort != null) track.licenseShort!,
          if (origin != null) origin,
        ].join(' · '),
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: theme.textTheme.bodySmall
            ?.copyWith(color: YxColors.of(context).textSecondary),
      ),
      // 许可必须展示（FR-2.2），但一行的位置有限：徽标压缩到副标题里，
      // 行尾给「查看来源」（pageUrl）一个正式的出口。
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (track.pageUrl != null)
            IconButton(
              icon: const Icon(Icons.open_in_new, size: 18),
              tooltip: context.tr('查看来源'),
              onPressed: () => openSourcePage(context, ref, track.pageUrl!),
            ),
          IconButton(
            icon: const Icon(Icons.play_arrow, size: 22),
            tooltip: context.tr('试听'),
            // §6.4 试听：流地址直接交给播放器（playStream 不走队列/历史/
            // 断点——那是本地库的曲才有的待遇）。
            onPressed: playTrack,
          ),
          track.canDownload
              ? IconButton(
                  icon: const Icon(Icons.download, size: 20),
                  tooltip: context.tr('下载'),
                  onPressed: () =>
                      enqueueSourceDownloads(context, ref, [track]),
                )
              : IconButton(
                  // §13.2：audiodownload_allowed=false 时置灰并说明仅可试听。
                  icon: Icon(Icons.download_outlined,
                      size: 20, color: theme.disabledColor),
                  tooltip: context.tr('该曲目不提供下载，仅可试听'),
                  onPressed: null,
                ),
        ],
      ),
    );
  }
}

/// 把曲目加进下载队列（单首的「下载」和专辑页的「全部下载」共用）。
///
/// §18.9 仅 Wi-Fi 下载：走计费网络时先拦一下，给个「仍要下载」——只管
/// 这一次，不去改设置。音质档位来自设置页（config.json §8.2
/// download.qualityTier）；「自动」档在这里落地（requirements §4.4）：
/// 计费网络 → 省空间，否则 → 无损优先。
Future<void> enqueueSourceDownloads(
    BuildContext context, WidgetRef ref, List<SourceTrack> tracks,
    {bool allowMetered = false}) async {
  if (tracks.isEmpty) return;
  final source = ref.read(musicSourceProvider);
  final config = ref.read(appConfigProvider);
  final metered = await ref.read(meteredNetworkProvider)();
  if (!allowMetered && config.downloadWifiOnly && metered) {
    if (!context.mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(
      content: Text(context.tr('正在用移动数据，已设为仅 Wi-Fi 下载')),
      action: SnackBarAction(
        label: context.tr('仍要下载'),
        onPressed: () =>
            enqueueSourceDownloads(context, ref, tracks, allowMetered: true),
      ),
    ));
    return;
  }
  var tier = QualityTier.parse(config.downloadQualityTier);
  if (tier == QualityTier.auto) {
    tier = metered ? QualityTier.compact : QualityTier.losslessFirst;
  }
  final repo = ref.read(downloadRepositoryProvider);
  // 先把结局收成一句话再碰 context：await 之后 context 得重新过 mounted
  // 检查，收口到一处比各分支各查一遍清爽。
  var added = 0;
  String? failure;
  for (final track in tracks) {
    try {
      final spec = await source.resolveDownload(track, tier);
      await repo.enqueue(DownloadRequest(
        sourceId: track.sourceId,
        remoteId: track.remoteId,
        url: spec.url,
        format: spec.format,
        title: track.title,
        artist: track.artist,
        album: track.album,
        quality: spec.quality,
        // 许可与来源页必须跟着任务走（§6.5 sidecar 存档）。
        license: track.license,
        pageUrl: track.pageUrl,
        coverUrl: track.coverUrl,
      ));
      added++;
    } on SourceException catch (e) {
      failure ??= sourceErrorText(e);
    } on Object catch (e) {
      failure ??= yxTr('下载没成：{error}', {'error': e});
    }
  }
  if (added > 0) ref.invalidate(downloadsProvider);
  if (!context.mounted) return;
  final String message;
  if (tracks.length == 1) {
    message = failure ??
        context.tr('已加入下载队列：{title}', {'title': tracks.single.title});
  } else if (failure == null) {
    message = context.tr('已加入下载队列：{n} 首', {'n': added});
  } else {
    message = context.tr('已加入 {added} 首，{failed} 首没成：{failure}', {
      'added': added,
      'failed': tracks.length - added,
      'failure': failure,
    });
  }
  ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(message)));
}

/// 曲源错误的降级文案（§6.4）。认不出的码原样带出——验收期把错误藏起来
/// 等于把 bug 藏起来（views.dart 的立场）。
String sourceErrorText(SourceException e) {
  switch (e.code) {
    case SourceException.network:
      return yxTr('曲源暂不可用，稍后再试');
    case SourceException.quota:
      return yxTr('今日额度用尽，明天再试');
    case SourceException.notDownloadable:
      return yxTr('该曲目不提供下载，仅可试听');
    case SourceException.unconfigured:
      return yxTr('曲源还没配置');
    default:
      return '$e';
  }
}

/// 「查看来源」：在系统浏览器里打开曲源页面。
///
/// 有原生端的平台（Windows、Android）走 `DesktopHost.openUrl`：原生端只放行
/// 已知的曲源页面 / 授权页地址（两端的白名单一致），没有浏览器能接时回 false，
/// 这里提示手动打开。以前是按平台名起子进程（cmd / xdg-open / open），Android
/// 一个分支都对不上——点了没有任何反应。
/// 没有原生端的（Linux / macOS）退回 xdg-open / open：和 transcode_dialog 的
/// 「打开输出目录」同一个套路，退出码不检查（explorer 那条注释的原因在这里
/// 同样成立）。
Future<void> openSourcePage(
    BuildContext context, WidgetRef ref, String url) async {
  final host = ref.read(desktopHostProvider);
  if (host.mediaSupported) {
    final opened = await host.openUrl(Uri.parse(url));
    if (!opened && context.mounted) {
      ScaffoldMessenger.maybeOf(context)?.showSnackBar(SnackBar(
          content: Text(context.tr('没能打开浏览器，请手动打开：{url}', {'url': url}))));
    }
    return;
  }
  if (YxPlatform.isLinux) {
    await Process.run('xdg-open', [url]);
  } else if (YxPlatform.isMacOS) {
    await Process.run('open', [url]);
  }
}

class _Cover extends StatelessWidget {
  const _Cover({required this.url});

  final String? url;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    Widget placeholder = Container(
      width: 48,
      height: 48,
      decoration: BoxDecoration(
        color: theme.colorScheme.surfaceContainerHighest,
        borderRadius: const BorderRadius.all(YxRadii.cover),
      ),
      child: Icon(Icons.music_note_outlined,
          size: 24, color: theme.colorScheme.onSurfaceVariant),
    );
    if (url == null || url!.isEmpty) return placeholder;
    return ClipRRect(
      borderRadius: const BorderRadius.all(YxRadii.cover),
      child: Image.network(
        url!,
        width: 48,
        height: 48,
        fit: BoxFit.cover,
        errorBuilder: (_, __, ___) => placeholder,
      ),
    );
  }
}

/// clientId 没配的指引（§6.4：发现页整块不展示）。文案给出解法而不是
/// 报错码：常规通路是设置页「在线曲源」卡片（M5 起支持）；
/// --dart-define 仍可用（开发者盖板，优先级在 config 之上）。
class _UnconfiguredView extends StatelessWidget {
  const _UnconfiguredView();

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final hasEnvId =
        const String.fromEnvironment('YINXIA_JAMENDO_CLIENT_ID').isNotEmpty;
    final body = hasEnvId
        ? context.tr('发现页从开放授权曲库（Jamendo）取内容，音乐库不受影响。')
        : context.tr(
            '发现页从开放授权曲库（Jamendo）取内容，到「设置 → 在线曲源」里打开 Internet Archive，或填一个免费的 Jamendo clientId 就能用了。音乐库不受影响。');
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(32),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(Icons.travel_explore_outlined,
                size: 72, color: theme.colorScheme.primary),
            const SizedBox(height: 16),
            Text(context.tr('在线曲库还没配置'), style: theme.textTheme.titleLarge),
            const SizedBox(height: 8),
            Text(
              body,
              textAlign: TextAlign.center,
              style: theme.textTheme.bodyMedium
                  ?.copyWith(color: YxColors.of(context).textSecondary),
            ),
          ],
        ),
      ),
    );
  }
}
