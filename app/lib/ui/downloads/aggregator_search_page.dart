// 免登录多源聚合搜索、在线试听与一键下载页（参考 LenoMusic）。
// 与现有 QQ Cookie 下载器完全独立并存；试听直走 PlayerService.playStream，
// 下载复用 TargetFolderPicker（本地目录 / Google Drive + 新建文件夹）与离线缓存直转。
library;

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:yinxia/l10n/yx_l10n.dart';

import '../../config/providers.dart';
import '../../features/downloads/aggregator_models.dart';
import '../../features/downloads/aggregator_providers.dart';
import '../../features/downloads/download_destination.dart';
import '../../features/downloads/providers.dart' show downloadSettingsProvider;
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
import 'target_folder_picker.dart';

class AggregatorSearchPage extends ConsumerStatefulWidget {
  const AggregatorSearchPage({super.key, this.embedded = false});

  /// 为 true 时嵌在壳的内容区里（侧栏「在线搜歌」），不重复画 AppBar。
  final bool embedded;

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

  Future<void> _preview(AggregatorTrack track) async {
    final key = track.uniqueKey;
    if (_busyKeys.contains(key)) return;
    final list = List<AggregatorTrack>.of(_results);
    final startIdx = list.indexWhere((e) => e.uniqueKey == key);
    if (startIdx < 0) return;

    final client = ref.read(aggregatorClientProvider);
    final player = ref.read(playerServiceProvider);
    final session = _session;
    final queueItems = [
      for (final item in list)
        StreamQueueItem(
          id: item.uniqueKey,
          meta: StreamPreviewMeta(
            title: item.title,
            artist: item.artist,
            album: item.album,
            coverUrl: item.coverUrl,
            durationMs: item.durationSec * 1000,
          ),
          resolveUrl: () async {
            final hit = session.resolvedCache[item.uniqueKey] ??
                await client.resolveUrl(item);
            session.resolvedCache[item.uniqueKey] = hit;
            return hit.url;
          },
        ),
    ];

    setState(() {
      _busyKeys.add(key);
      _rowStatus[key] = context.tr('正在解析免登录直链…');
      _rowProgress[key] = null;
    });
    try {
      await player.playStreamQueue(queueItems, startIndex: startIdx);
      final hit = session.resolvedCache[key];
      if (!mounted) return;
      if (hit != null) {
        setState(() {
          _rowStatus[key] =
              context.tr('正在试听（{ext}）', {'ext': hit.ext.toUpperCase()});
        });
      }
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

  static String _fmtDuration(int sec) {
    if (sec <= 0) return '';
    final m = sec ~/ 60;
    final s = sec % 60;
    return '$m:${s.toString().padLeft(2, '0')}';
  }

  static String _fmtSize(int bytes) {
    if (bytes <= 0) return '';
    return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
  }

  String _sourceLabel(BuildContext context, AggregatorSource src) =>
      switch (src) {
        AggregatorSource.qq => context.tr('QQ 聚合'),
        AggregatorSource.netease => context.tr('网易云'),
        AggregatorSource.kugou => context.tr('酷狗'),
        AggregatorSource.kuwo => context.tr('酷我'),
        AggregatorSource.yinyueku => context.tr('音乐库'),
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
      body: Column(
        children: [
          InkWell(
            onTap: () => _pickDestination(fallbackDir),
            child: Container(
              width: double.infinity,
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
              decoration: BoxDecoration(
                color: colors.fill,
                border: Border(bottom: BorderSide(color: colors.divider)),
              ),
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
                        'path':
                            dest.displayLabel(fallbackLocalDir: fallbackDir),
                      }),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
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
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 12, 16, 6),
            child: Row(
              children: [
                Expanded(
                  child: TextField(
                    controller: _searchCtrl,
                    textInputAction: TextInputAction.search,
                    onSubmitted: (_) => _runSearch(),
                    decoration: InputDecoration(
                      hintText: context.tr('免登录搜索歌名、歌手…'),
                      prefixIcon: const Icon(Icons.search, size: 20),
                      isDense: true,
                      border: const OutlineInputBorder(),
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                FilledButton(
                  onPressed: _searching ? null : _runSearch,
                  child: Text(context.tr('搜索')),
                ),
              ],
            ),
          ),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
            child: Wrap(
              spacing: 8,
              runSpacing: 6,
              children: [
                for (final src in AggregatorSource.values)
                  FilterChip(
                    label: Text(_sourceLabel(context, src)),
                    selected: _sources.contains(src),
                    visualDensity: VisualDensity.compact,
                    onSelected: (v) {
                      setState(() {
                        if (v) {
                          _sources.add(src);
                        } else if (_sources.length > 1) {
                          _sources.remove(src);
                        }
                      });
                    },
                  ),
              ],
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 2, 16, 8),
            child: Align(
              alignment: Alignment.centerLeft,
              child: Text(
                context.tr('使用公开聚合接口，无需登录 QQ；不发送任何账号凭证。若某源失效可取消勾选。'),
                style: Theme.of(context)
                    .textTheme
                    .bodySmall
                    ?.copyWith(color: colors.textSecondary),
              ),
            ),
          ),
          const Divider(height: 1),
          Expanded(
            child: _searching
                ? const Center(child: CircularProgressIndicator())
                : _error != null
                    ? Center(
                        child: Padding(
                          padding: const EdgeInsets.all(24),
                          child: Text(
                            _error!,
                            style: TextStyle(color: colors.primary),
                          ),
                        ),
                      )
                    : _results.isEmpty
                        ? Center(
                            child: Text(
                              context.tr('输入关键词搜索即可直接试听或下载'),
                              style: TextStyle(color: colors.textSecondary),
                            ),
                          )
                        : ListView.separated(
                            itemCount: _results.length,
                            separatorBuilder: (_, __) =>
                                const Divider(height: 1),
                            itemBuilder: (context, index) {
                              final t = _results[index];
                              final key = t.uniqueKey;
                              final status = _rowStatus[key];
                              final progress = _rowProgress[key];
                              final busy = _busyKeys.contains(key);
                              final meta = [
                                _sourceLabel(context, t.source),
                                if (t.artist.isNotEmpty) t.artist,
                                if (t.album.isNotEmpty) t.album,
                                if (t.durationSec > 0)
                                  _fmtDuration(t.durationSec),
                                if (t.ext.isNotEmpty) t.ext.toUpperCase(),
                                if (t.sizeBytes > 0) _fmtSize(t.sizeBytes),
                              ].join(' · ');

                              return InkWell(
                                onDoubleTap: busy ? null : () => _preview(t),
                                child: ListTile(
                                  title: Text(
                                    t.title,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                  ),
                                  subtitle: Column(
                                    crossAxisAlignment:
                                        CrossAxisAlignment.start,
                                    children: [
                                      Text(
                                        meta,
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: TextStyle(
                                          color: colors.textSecondary,
                                          fontSize: 12,
                                        ),
                                      ),
                                      if (status != null) ...[
                                        const SizedBox(height: 2),
                                        Text(
                                          status,
                                          maxLines: 2,
                                          overflow: TextOverflow.ellipsis,
                                          style: TextStyle(
                                            fontSize: 11,
                                            color: colors.primary,
                                          ),
                                        ),
                                      ],
                                      if (busy) ...[
                                        const SizedBox(height: 4),
                                        LinearProgressIndicator(
                                            value: progress),
                                      ],
                                    ],
                                  ),
                                  trailing: Row(
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      IconButton(
                                        tooltip: context.tr('试听'),
                                        icon: const Icon(
                                            Icons.play_arrow_rounded),
                                        onPressed:
                                            busy ? null : () => _preview(t),
                                      ),
                                      IconButton(
                                        tooltip: context.tr('下载'),
                                        icon:
                                            const Icon(Icons.download_rounded),
                                        onPressed:
                                            busy ? null : () => _download(t),
                                      ),
                                    ],
                                  ),
                                ),
                              );
                            },
                          ),
          ),
        ],
      ),
    );
  }
}
