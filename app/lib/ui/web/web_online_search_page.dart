// 网页端「在线搜歌」页（纯 Dart，不依赖 dart:io / package:web）。
// 通过已配置的 Cloudflare Worker（/aggregator/search 与 /aggregator/resolve）
// 绕开浏览器 CORS 限制，脱离电脑客户端也能直接搜歌并按列表连续播放。
library;

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:yinxia/l10n/yx_l10n.dart';

import '../../features/downloads/aggregator_grouping.dart';
import '../../features/downloads/aggregator_models.dart';
import '../../playback/player_providers.dart';
import '../../playback/player_service.dart'
    show StreamPreviewMeta, StreamQueueItem;
import '../downloads/online_search_widgets.dart';
import '../theme/theme.dart';

/// 网页端聚合搜歌 API 抽象（由 web_main.dart 注入基于 Cloudflare Worker 的实现）。
abstract class WebAggregatorApi {
  bool get isConfigured;

  /// 当前已配置的 Worker 地址（可空）。
  String get workerUrl => '';

  /// 手动保存/更新 Worker 地址（无需登录云盘即可使用在线搜歌）。
  void setWorkerUrl(String url) {}

  Future<List<AggregatorTrack>> search(
    String keyword, {
    required Set<AggregatorSource> sources,
  });

  Future<AggregatorResolved> resolve(AggregatorTrack track);
}

final webAggregatorApiProvider = Provider<WebAggregatorApi?>((ref) => null);

/// 网页端「在线搜歌」跨页签会话状态。
class WebOnlineSearchSession {
  String keyword = '';
  final Set<AggregatorSource> sources = <AggregatorSource>{
    AggregatorSource.netease,
    AggregatorSource.qq,
    AggregatorSource.kugou,
    AggregatorSource.kuwo,
  };
  List<AggregatorTrack> results = const [];
  final Map<String, AggregatorResolved> resolvedCache = {};
  final Map<String, String> rowStatus = {};
  String? error;
}

final webOnlineSearchSessionProvider =
    Provider<WebOnlineSearchSession>((ref) => WebOnlineSearchSession());

class WebOnlineSearchPage extends ConsumerStatefulWidget {
  const WebOnlineSearchPage({super.key, this.embedded = false});

  final bool embedded;

  @override
  ConsumerState<WebOnlineSearchPage> createState() =>
      _WebOnlineSearchPageState();
}

class _WebOnlineSearchPageState extends ConsumerState<WebOnlineSearchPage> {
  late final WebOnlineSearchSession _session;
  final _searchCtrl = TextEditingController();
  final _workerCtrl = TextEditingController();
  final _busyKeys = <String>{};
  bool _searching = false;

  static const _supportedSources = <AggregatorSource>[
    AggregatorSource.netease,
    AggregatorSource.qq,
    AggregatorSource.kugou,
    AggregatorSource.kuwo,
  ];

  @override
  void initState() {
    super.initState();
    _session = ref.read(webOnlineSearchSessionProvider);
    _searchCtrl.text = _session.keyword;
    _searchCtrl.addListener(() => _session.keyword = _searchCtrl.text);
  }

  @override
  void dispose() {
    _session.keyword = _searchCtrl.text;
    _searchCtrl.dispose();
    _workerCtrl.dispose();
    super.dispose();
  }

  void _saveWorkerUrl(WebAggregatorApi api) {
    final raw = _workerCtrl.text.trim().replaceFirst(RegExp(r'/+$'), '');
    if (!raw.startsWith('https://') && !raw.startsWith('http://')) return;
    api.setWorkerUrl(raw);
    setState(() {});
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

  Future<void> _runSearch() async {
    final api = ref.read(webAggregatorApiProvider);
    if (api == null || !api.isConfigured) return;
    final kw = _searchCtrl.text.trim();
    if (kw.isEmpty || _session.sources.isEmpty) return;

    setState(() {
      _searching = true;
      _session.error = null;
      _session.rowStatus.clear();
    });
    try {
      final list = await api.search(kw, sources: Set.of(_session.sources));
      if (!mounted) return;
      setState(() {
        _session.results = list;
        _searching = false;
      });
    } on Object catch (e) {
      if (!mounted) return;
      setState(() {
        _searching = false;
        _session.error = e.toString();
      });
    }
  }

  Future<void> _preview(AggregatorGroup group) async {
    final api = ref.read(webAggregatorApiProvider);
    if (api == null || !api.isConfigured) return;
    final track = group.primary;
    final key = track.uniqueKey;
    if (_busyKeys.contains(key)) return;
    final groups = groupAggregatorTracks(_session.results);
    final startIdx = groups.indexWhere((g) => g.primary.uniqueKey == key);
    if (startIdx < 0) return;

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
            final cached = session.resolvedCache[g.primary.uniqueKey];
            if (cached != null) return cached.url;
            Object? lastError;
            for (var i = 0; i < g.tracks.length; i++) {
              final cand = g.tracks[i];
              try {
                final hit = await api.resolve(cand);
                session.resolvedCache[g.primary.uniqueKey] = hit;
                session.resolvedCache[cand.uniqueKey] = hit;
                if (i > 0 && mounted) {
                  ScaffoldMessenger.of(context)
                    ..hideCurrentSnackBar()
                    ..showSnackBar(SnackBar(
                      content: Text(context.tr('已自动切换至 {source}', {
                        'source': _sourceLabel(context, cand.source),
                      })),
                      duration: const Duration(milliseconds: 1800),
                    ));
                }
                return hit.url;
              } on Object catch (e) {
                lastError = e;
              }
            }
            if (lastError != null) throw lastError;
            throw StateError('无法解析直链');
          },
        ),
    ];

    final prevStatus = session.rowStatus[key];
    setState(() {
      _busyKeys.add(key);
      session.rowStatus[key] = context.tr('正在解析免登录直链…');
    });
    try {
      await player.playStreamQueue(queueItems, startIndex: startIdx);
      if (!mounted) return;
      // 播放状态由行高亮与律动图标实时反映，不再把「正在试听」永久留在 rowStatus 里。
      setState(() {
        if (prevStatus != null && prevStatus != context.tr('正在解析免登录直链…')) {
          session.rowStatus[key] = prevStatus;
        } else {
          session.rowStatus.remove(key);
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
        setState(() => _busyKeys.remove(key));
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final colors = YxColors.of(context);
    final api = ref.watch(webAggregatorApiProvider);
    final configured = api != null && api.isConfigured;
    final horizontalPad = MediaQuery.of(context).size.width < 600 ? 16.0 : 20.0;

    final activeStreamKey = ref.watch(
      playerServiceProvider.select((s) {
        if (!s.hasStreamQueue) return null;
        final i = s.streamIndex;
        if (i < 0 || i >= s.streamQueue.length) return null;
        return s.streamQueue[i].id;
      }),
    );

    final groups = groupAggregatorTracks(_session.results);
    return Scaffold(
      appBar: widget.embedded ? null : AppBar(title: Text(context.tr('在线搜歌'))),
      body: Align(
        alignment: Alignment.topCenter,
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 1080),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Padding(
                padding:
                    EdgeInsets.fromLTRB(horizontalPad, 12, horizontalPad, 8),
                child: Row(
                  children: [
                    Expanded(
                      child: TextField(
                        controller: _searchCtrl,
                        enabled: configured,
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
                      onPressed:
                          (!configured || _searching) ? null : _runSearch,
                      child: Text(context.tr('搜索')),
                    ),
                  ],
                ),
              ),
              Padding(
                padding:
                    EdgeInsets.fromLTRB(horizontalPad, 0, horizontalPad, 6),
                child: SingleChildScrollView(
                  scrollDirection: Axis.horizontal,
                  child: Row(
                    children: [
                      for (var i = 0; i < _supportedSources.length; i++) ...[
                        if (i > 0) const SizedBox(width: 6),
                        Builder(
                          builder: (context) {
                            final src = _supportedSources[i];
                            return FilterChip(
                              label: Text(
                                _sourceLabel(context, src),
                                style: const TextStyle(fontSize: 12),
                              ),
                              labelPadding:
                                  const EdgeInsets.symmetric(horizontal: 6),
                              padding:
                                  const EdgeInsets.symmetric(horizontal: 4),
                              selected: _session.sources.contains(src),
                              visualDensity: VisualDensity.compact,
                              materialTapTargetSize:
                                  MaterialTapTargetSize.shrinkWrap,
                              onSelected: (v) {
                                setState(() {
                                  if (v) {
                                    _session.sources.add(src);
                                  } else if (_session.sources.length > 1) {
                                    _session.sources.remove(src);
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
              Padding(
                padding:
                    EdgeInsets.fromLTRB(horizontalPad, 0, horizontalPad, 10),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      configured
                          ? context.tr('使用公开聚合接口，无需登录 QQ；不发送任何账号凭证。若某源失效可取消勾选。')
                          : context.tr('请先配置 Cloudflare Worker 服务地址'),
                      style: Theme.of(context).textTheme.bodySmall?.copyWith(
                            color: configured
                                ? colors.textTertiary
                                : colors.warning,
                          ),
                    ),
                    if (!configured && api != null) ...[
                      const SizedBox(height: 8),
                      Row(
                        children: [
                          Expanded(
                            child: TextField(
                              controller: _workerCtrl,
                              onSubmitted: (_) => _saveWorkerUrl(api),
                              decoration: InputDecoration(
                                hintText:
                                    'https://yinxia-oauth.xxx.workers.dev',
                                isDense: true,
                                filled: true,
                                fillColor: colors.card,
                                border: OutlineInputBorder(
                                  borderRadius: BorderRadius.circular(10),
                                ),
                              ),
                            ),
                          ),
                          const SizedBox(width: 8),
                          OutlinedButton(
                            onPressed: () => _saveWorkerUrl(api),
                            child: Text(context.tr('保存')),
                          ),
                        ],
                      ),
                    ],
                  ],
                ),
              ),
              const Divider(height: 1),
              Expanded(
                child: _searching
                    ? const Center(child: CircularProgressIndicator())
                    : _session.error != null
                        ? OnlineSearchEmptyView(
                            icon: Icons.error_outline_rounded,
                            message: _session.error!,
                          )
                        : _session.results.isEmpty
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
                                  return OnlineSearchTrackRow(
                                    index: index,
                                    track: t,
                                    sourceLabel: badge,
                                    active: key == activeStreamKey,
                                    busy: _busyKeys.contains(key),
                                    status: _session.rowStatus[key],
                                    playTooltip: context.tr('试听'),
                                    onPlay: () => _preview(g),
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
