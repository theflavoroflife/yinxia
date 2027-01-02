// 免登录多源聚合搜索、在线试听与一键下载页（参考 LenoMusic）。
// 与现有 QQ Cookie 下载器完全独立并存；试听直走 PlayerService.playStream，
// 下载复用 TargetFolderPicker（本地目录 / Google Drive + 新建文件夹）与离线缓存直转。
library;

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:yinxia/l10n/yx_l10n.dart';

import '../../config/providers.dart';
import '../../features/downloads/aggregator_grouping.dart';
import '../../features/downloads/aggregator_models.dart';
import '../../features/downloads/aggregator_providers.dart';
import '../../features/downloads/download_destination.dart';
import '../../features/downloads/providers.dart' show downloadSettingsProvider;
import '../../features/library/data/library_repository.dart' show TrackFilter;
import '../../features/library/providers.dart' show libraryRepositoryProvider;
import '../../features/playlist/online_favorites.dart';
import '../../features/playlist/providers.dart'
    show
        favoriteIdsProvider,
        favoriteTracksProvider,
        playlistRepositoryProvider;
import '../../playback/player_providers.dart';
import '../../playback/player_service.dart'
    show StreamPreviewMeta, StreamQueueItem;
import '../shell/window_frame.dart'
    show
        CaptionScope,
        ExcludeFromCaption,
        WindowButtons,
        aggregatorCaptionRouteName,
        captionRegionsProvider,
        windowFrameProvider;
import '../theme/theme.dart';
import 'online_search_widgets.dart';
import 'target_folder_picker.dart';

/// 弹出「在线搜歌」下载保存位置选择器（供手机端「发现」页签栏右侧图标与桌面端共用）。
Future<bool> pickAggregatorDestination(
  BuildContext context,
  WidgetRef ref,
) async {
  final fallbackDir = ref.read(downloadSettingsProvider).valueOrNull?.dir ?? '';
  final cfg = ref.read(appConfigProvider);
  final current = DownloadDestination.fromJson(cfg.qqDownloadDestinationJson);
  final picked = await showTargetFolderPicker(
    context,
    current: current,
    fallbackLocalDir: fallbackDir,
  );
  if (picked == null) return false;
  cfg.qqDownloadDestinationJson = picked.toJson();
  await cfg.save();
  return true;
}

class AggregatorSearchPage extends ConsumerStatefulWidget {
  const AggregatorSearchPage({
    super.key,
    this.embedded = false,
    this.compactHeader = false,
  });

  /// 为 true 时嵌在壳的内容区里（侧栏「在线搜歌」），不重复画 AppBar。
  final bool embedded;

  /// 为 true 时收起顶部的「保存到」横条和公开接口说明文字（手机端「发现」Tab 用，
  /// 保存位置按钮由壳放在页签栏右侧，腾出更多歌曲列表空间）。
  final bool compactHeader;

  @override
  ConsumerState<AggregatorSearchPage> createState() =>
      _AggregatorSearchPageState();
}

class _AggregatorSearchPageState extends ConsumerState<AggregatorSearchPage> {
  late final AggregatorSearchSession _session;
  final _searchCtrl = TextEditingController();
  final _rowProgress = <String, double?>{};
  final _busyKeys = <String>{};

  bool _searching = false;

  Set<AggregatorSource> get _sources => _session.sources;
  Map<String, AggregatorResolved> get _resolvedCache => _session.resolvedCache;
  Map<String, String> get _rowStatus => _session.rowStatus;
  List<AggregatorTrack> get _results => _session.results;
  set _results(List<AggregatorTrack> v) => _session.results = v;
  String? get _error => _session.error;
  set _error(String? v) => _session.error = v;

  @override
  void initState() {
    super.initState();
    // 在 initState 里取 provider 引用，避免 dispose 时才懒求值读 ref。
    _session = ref.read(aggregatorSearchSessionProvider);
    _searchCtrl.text = _session.keyword;
    _searchCtrl.addListener(() => _session.keyword = _searchCtrl.text);
  }

  @override
  void dispose() {
    _session.keyword = _searchCtrl.text;
    _searchCtrl.dispose();
    super.dispose();
  }

  DownloadDestination _currentDestination() {
    final raw = ref.read(appConfigProvider).qqDownloadDestinationJson;
    return DownloadDestination.fromJson(raw);
  }

  Future<void> _pickDestination(String fallbackLocalDir) async {
    final picked = await showTargetFolderPicker(
      context,
      current: _currentDestination(),
      fallbackLocalDir: fallbackLocalDir,
    );
    if (picked == null) return;
    final cfg = ref.read(appConfigProvider);
    cfg.qqDownloadDestinationJson = picked.toJson();
    await cfg.save();
    if (mounted) setState(() {});
  }

  Future<void> _runSearch() async {
    final kw = _searchCtrl.text.trim();
    if (kw.isEmpty || _sources.isEmpty) return;
    setState(() {
      _searching = true;
      _error = null;
      _rowStatus.clear();
      _rowProgress.clear();
    });
    try {
      final list = await ref
          .read(aggregatorClientProvider)
          .search(kw, sources: Set.of(_sources));
      if (!mounted) return;
      setState(() {
        _results = list;
        _searching = false;
      });
    } on Object catch (e) {
      if (!mounted) return;
      setState(() {
        _searching = false;
        _error = e.toString();
      });
    }
  }

  Future<void> _preview(AggregatorGroup group) async {
    final track = group.primary;
    final key = track.uniqueKey;
    if (_busyKeys.contains(key)) return;
    final groups = groupAggregatorTracks(_results);
    final startIdx = groups.indexWhere((g) => g.primary.uniqueKey == key);
    if (startIdx < 0) return;

    final client = ref.read(aggregatorClientProvider);
    final player = ref.read(playerServiceProvider);
    final session = _session;
    final queueItems = [
      for (final g in groups)
        StreamQueueItem(
          id: g.primary.uniqueKey,
          meta: StreamPreviewMeta(
            title: g.primary.title,
            artist: g.primary.artist,
            album: g.primary.album,
            coverUrl: g.primary.coverUrl,
            durationMs: g.primary.durationSec * 1000,
          ),
          resolveUrl: () async {
            final relay = ref.read(streamRelayProvider);
            Future<String> toPlayable(
              AggregatorTrack picked,
              AggregatorResolved resolved,
            ) {
              if (picked.source == AggregatorSource.youtube) {
                return relay.wrap(resolved.url, useProxy: true, chunked: true);
              }
              if (picked.source == AggregatorSource.bilibili) {
                return relay.wrap(
                  resolved.url,
                  headers: const {
                    'Referer': 'https://www.bilibili.com/',
                    'User-Agent':
                        'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 '
                            '(KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36',
                  },
                );
              }
              return Future.value(resolved.url);
            }

            final cached = session.resolvedCache[g.primary.uniqueKey];
            if (cached != null) return toPlayable(g.primary, cached);
            final res = await resolveWithFallback(client, g.tracks);
            session.resolvedCache[g.primary.uniqueKey] = res.resolved;
            session.resolvedCache[res.track.uniqueKey] = res.resolved;
            if (res.switched && mounted) {
              ScaffoldMessenger.of(context)
                ..hideCurrentSnackBar()
                ..showSnackBar(SnackBar(
                  content: Text(context.tr('已自动切换至 {source}', {
                    'source': _sourceLabel(context, res.track.source),
                  })),
                  duration: const Duration(milliseconds: 1800),
                ));
            }
            return toPlayable(res.track, res.resolved);
          },
        ),
    ];

    final prevStatus = _rowStatus[key];
    setState(() {
      _busyKeys.add(key);
      _rowStatus[key] = context.tr('正在解析免登录直链…');
      _rowProgress[key] = null;
    });
    try {
      await player.playStreamQueue(queueItems, startIndex: startIdx);
      if (!mounted) return;
      // 播放状态由行高亮与律动图标实时反映，不再把「正在试听」永久留在 rowStatus 里；
      // 若此前已有「已下载」文案则还原它。
      setState(() {
        if (prevStatus != null && prevStatus != context.tr('正在解析免登录直链…')) {
          _rowStatus[key] = prevStatus;
        } else {
          _rowStatus.remove(key);
        }
      });
    } on Object catch (e) {
      session.rowStatus[key] = e.toString();
      if (!mounted) return;
      setState(() {});
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text(e.toString())));
    } finally {
      if (mounted) {
        setState(() {
          _busyKeys.remove(key);
          _rowProgress.remove(key);
        });
      }
    }
  }

  Future<void> _toggleFavorite(AggregatorTrack track) async {
    final notifier = ref.read(onlineFavoritesProvider.notifier);
    if (notifier.containsTrack(track)) {
      await notifier.toggle(track);
      return;
    }
    // 先检查本地音乐库是否已有同一首歌：有则直接收藏音乐库那首（不重复）。
    try {
      final res = await ref
          .read(libraryRepositoryProvider)
          .queryTracks(filter: TrackFilter(search: track.title), limit: 30);
      final match = findMatchingLibraryTrack(track, res.items);
      if (match != null) {
        await ref.read(playlistRepositoryProvider).setFavorite(match.id, true);
        ref.invalidate(favoriteIdsProvider);
        ref.invalidate(favoriteTracksProvider);
        if (mounted) {
          ScaffoldMessenger.of(context)
            ..hideCurrentSnackBar()
            ..showSnackBar(SnackBar(
              content: Text(context.tr('已在音乐库中，已为你收藏')),
              duration: const Duration(milliseconds: 1800),
            ));
        }
        return;
      }
    } on Object {
      // 查库失败时退回直接写入在线收藏。
    }
    final added = await notifier.toggle(track);
    if (mounted) {
      ScaffoldMessenger.of(context)
        ..hideCurrentSnackBar()
        ..showSnackBar(SnackBar(
          content: Text(added ? context.tr('已加入我喜欢的') : context.tr('已取消收藏')),
          duration: const Duration(milliseconds: 1400),
        ));
    }
  }

  Future<void> _download(AggregatorTrack track) async {
    final key = track.uniqueKey;
    if (_busyKeys.contains(key)) return;
    final cfg = ref.read(appConfigProvider);
    setState(() {
      _busyKeys.add(key);
      _rowStatus[key] = context.tr('准备下载…');
      _rowProgress[key] = null;
    });
    try {
      final res = await ref.read(aggregatorDownloadPipelineProvider).download(
        track,
        destination: _currentDestination(),
        autoAddDriveSource: cfg.qqAutoAddDriveSource,
        downloadLyrics: cfg.qqDownloadLyrics,
        preResolved: _resolvedCache[key],
        onStatus: (status, progress) {
          if (!mounted) return;
          setState(() {
            _rowStatus[key] = status;
            _rowProgress[key] = progress;
          });
        },
      );
      if (!mounted) return;
      setState(() => _rowStatus[key] = res.message);
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text(res.message)));
    } on Object catch (e) {
      if (!mounted) return;
      setState(() => _rowStatus[key] = e.toString());
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text(e.toString())));
    } finally {
      if (mounted) {
        setState(() {
          _busyKeys.remove(key);
          _rowProgress.remove(key);
        });
      }
    }
  }

  String _sourceLabel(BuildContext context, AggregatorSource src) =>
      switch (src) {
        AggregatorSource.qq => 'QQ',
        AggregatorSource.netease => context.tr('网易云'),
        AggregatorSource.kugou => context.tr('酷狗'),
        AggregatorSource.kuwo => context.tr('酷我'),
        AggregatorSource.yinyueku => context.tr('音乐库'),
        AggregatorSource.bilibili => context.tr('B站'),
        AggregatorSource.youtube => 'YouTube',
      };

  @override
  Widget build(BuildContext context) {
    final colors = YxColors.of(context);
    final config = ref.watch(appConfigProvider);
    final fallbackDir =
        ref.watch(downloadSettingsProvider).valueOrNull?.dir ?? '';
    final dest = DownloadDestination.fromJson(config.qqDownloadDestinationJson);

    final customFrame = ref.watch(windowFrameProvider);
    final route = ModalRoute.of(context);
    final registerCaption =
        customFrame && route?.settings.name == aggregatorCaptionRouteName;
    Widget controlsInCaption(Widget child) =>
        registerCaption && route?.animation != null
            ? ListenableBuilder(
                listenable: route!.animation!,
                child: child,
                builder: (context, child) => ExcludeFromCaption(
                  regions: ref.read(captionRegionsProvider),
                  scope: CaptionScope.aggregator,
                  child: child!,
                ),
              )
            : child;

    final activeStreamKey = ref.watch(
      playerServiceProvider.select((s) {
        if (!s.hasStreamQueue) return null;
        final i = s.streamIndex;
        if (i < 0 || i >= s.streamQueue.length) return null;
        return s.streamQueue[i].id;
      }),
    );

    final groups = groupAggregatorTracks(_results);
    return Scaffold(
      appBar: widget.embedded
          ? null
          : AppBar(
              toolbarHeight: YxShell.topBarHeight,
              automaticallyImplyLeading: false,
              leading: Navigator.of(context).canPop()
                  ? controlsInCaption(const BackButton())
                  : null,
              title: Text(context.tr('在线搜歌')),
              actions: [
                if (registerCaption) controlsInCaption(const WindowButtons()),
              ],
            ),
      body: Align(
        alignment: Alignment.topCenter,
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 1080),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (!widget.compactHeader)
                Padding(
                  padding: const EdgeInsets.fromLTRB(20, 14, 20, 0),
                  child: Material(
                    color: colors.fill,
                    borderRadius: BorderRadius.circular(10),
                    child: InkWell(
                      borderRadius: BorderRadius.circular(10),
                      onTap: () => _pickDestination(fallbackDir),
                      child: Padding(
                        padding: const EdgeInsets.symmetric(
                            horizontal: 14, vertical: 9),
                        child: Row(
                          children: [
                            Icon(
                              dest.isGoogleDrive
                                  ? Icons.cloud_upload_outlined
                                  : Icons.folder_outlined,
                              size: 18,
                              color: colors.primary,
                            ),
                            const SizedBox(width: 8),
                            Expanded(
                              child: Text(
                                context.tr('保存到：{path}', {
                                  'path': dest.displayLabel(
                                      fallbackLocalDir: fallbackDir),
                                }),
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(fontSize: 13),
                              ),
                            ),
                            Text(
                              context.tr('更改'),
                              style: TextStyle(
                                color: colors.primary,
                                fontWeight: FontWeight.w500,
                                fontSize: 13,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
              Padding(
                padding: EdgeInsets.fromLTRB(
                  widget.compactHeader ? 16 : 20,
                  widget.compactHeader ? 8 : 12,
                  widget.compactHeader ? 16 : 20,
                  8,
                ),
                child: Row(
                  children: [
                    Expanded(
                      child: TextField(
                        controller: _searchCtrl,
                        textInputAction: TextInputAction.search,
                        onChanged: (_) => setState(() {}),
                        onSubmitted: (_) => _runSearch(),
                        decoration: InputDecoration(
                          hintText: context.tr('免登录搜索歌名、歌手…'),
                          prefixIcon: const Icon(Icons.search, size: 20),
                          suffixIcon: _searchCtrl.text.isEmpty
                              ? null
                              : IconButton(
                                  icon:
                                      const Icon(Icons.close_rounded, size: 18),
                                  onPressed: () {
                                    _searchCtrl.clear();
                                    setState(() {});
                                  },
                                ),
                          isDense: true,
                          filled: true,
                          fillColor: colors.card,
                          border: OutlineInputBorder(
                            borderRadius: BorderRadius.circular(10),
                            borderSide: BorderSide(color: colors.divider),
                          ),
                          enabledBorder: OutlineInputBorder(
                            borderRadius: BorderRadius.circular(10),
                            borderSide: BorderSide(color: colors.divider),
                          ),
                        ),
                      ),
                    ),
                    const SizedBox(width: 10),
                    FilledButton(
                      style: FilledButton.styleFrom(
                        minimumSize: const Size(80, 42),
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(10),
                        ),
                      ),
                      onPressed: _searching ? null : _runSearch,
                      child: Text(context.tr('搜索')),
                    ),
                  ],
                ),
              ),
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 0, 16, 6),
                child: SingleChildScrollView(
                  scrollDirection: Axis.horizontal,
                  child: Row(
                    children: [
                      for (var i = 0;
                          i < AggregatorSource.values.length;
                          i++) ...[
                        if (i > 0) const SizedBox(width: 6),
                        Builder(
                          builder: (context) {
                            final src = AggregatorSource.values[i];
                            final selected = _sources.contains(src);
                            return FilterChip(
                              showCheckmark: false,
                              label: Text(
                                _sourceLabel(context, src),
                                style: TextStyle(
                                  fontSize: 12.5,
                                  fontWeight: selected
                                      ? FontWeight.w600
                                      : FontWeight.w400,
                                  color: selected
                                      ? colors.primary
                                      : colors.textSecondary,
                                ),
                              ),
                              shape: const StadiumBorder(),
                              side: BorderSide(
                                color: selected
                                    ? colors.primary.withValues(alpha: 0.48)
                                    : colors.divider,
                                width: 0.85,
                              ),
                              backgroundColor: colors.card,
                              selectedColor:
                                  colors.primary.withValues(alpha: 0.12),
                              labelPadding:
                                  const EdgeInsets.symmetric(horizontal: 8),
                              padding:
                                  const EdgeInsets.symmetric(horizontal: 4),
                              selected: selected,
                              visualDensity: VisualDensity.compact,
                              materialTapTargetSize:
                                  MaterialTapTargetSize.shrinkWrap,
                              onSelected: (v) {
                                setState(() {
                                  if (v) {
                                    _sources.add(src);
                                  } else if (_sources.length > 1) {
                                    _sources.remove(src);
                                  }
                                });
                              },
                            );
                          },
                        ),
                      ],
                    ],
                  ),
                ),
              ),
              if (!widget.compactHeader)
                Padding(
                  padding: const EdgeInsets.fromLTRB(20, 0, 20, 10),
                  child: Text(
                    context.tr('使用公开聚合接口，无需登录 QQ；不发送任何账号凭证。若某源失效可取消勾选。'),
                    style: Theme.of(context)
                        .textTheme
                        .bodySmall
                        ?.copyWith(color: colors.textTertiary),
                  ),
                ),
              const Divider(height: 1),
              Expanded(
                child: _searching
                    ? const Center(child: CircularProgressIndicator())
                    : _error != null
                        ? OnlineSearchEmptyView(
                            icon: Icons.error_outline_rounded,
                            message: _error!,
                          )
                        : _results.isEmpty
                            ? OnlineSearchEmptyView(
                                icon: Icons.manage_search_rounded,
                                message: context.tr('输入关键词搜索即可直接试听或下载'),
                              )
                            : ListView.separated(
                                padding: const EdgeInsets.symmetric(
                                    horizontal: 12, vertical: 8),
                                itemCount: groups.length,
                                separatorBuilder: (_, __) => Divider(
                                  height: 1,
                                  indent: 78,
                                  color: colors.divider.withValues(alpha: 0.5),
                                ),
                                itemBuilder: (context, index) {
                                  final g = groups[index];
                                  final t = g.primary;
                                  final key = t.uniqueKey;
                                  final primaryLabel =
                                      _sourceLabel(context, t.source);
                                  final badge = g.hasAlternates
                                      ? '$primaryLabel +${g.tracks.length - 1}'
                                      : primaryLabel;
                                  final onlineFavs =
                                      ref.watch(onlineFavoritesProvider);
                                  final isFav =
                                      onlineFavs.any((f) => f.uniqueKey == key);
                                  return OnlineSearchTrackRow(
                                    index: index,
                                    track: t,
                                    sourceLabel: badge,
                                    active: key == activeStreamKey,
                                    busy: _busyKeys.contains(key),
                                    status: _rowStatus[key],
                                    progress: _rowProgress[key],
                                    favorited: isFav,
                                    favoriteTooltip: isFav
                                        ? context.tr('取消收藏')
                                        : context.tr('收藏'),
                                    playTooltip: context.tr('试听'),
                                    downloadTooltip: context.tr('下载'),
                                    onPlay: () => _preview(g),
                                    onToggleFavorite: () => _toggleFavorite(t),
                                    onDownload: () => _download(t),
                                  );
                                },
                              ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
