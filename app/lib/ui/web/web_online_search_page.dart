// 网页端「在线搜歌」页（纯 Dart，不依赖 dart:io / package:web）。
// 通过已配置的 Cloudflare Worker（/aggregator/search 与 /aggregator/resolve）
// 绕开浏览器 CORS 限制，脱离电脑客户端也能直接搜歌并按列表连续播放。
library;

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:yinxia/l10n/yx_l10n.dart';

import '../../features/downloads/aggregator_models.dart';
import '../../playback/player_providers.dart';
import '../../playback/player_service.dart'
    show StreamPreviewMeta, StreamQueueItem;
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
        AggregatorSource.qq => context.tr('QQ 聚合'),
        AggregatorSource.netease => context.tr('网易云'),
        AggregatorSource.kugou => context.tr('酷狗'),
        AggregatorSource.kuwo => context.tr('酷我'),
        AggregatorSource.yinyueku => context.tr('音乐库'),
      };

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

  Future<void> _preview(AggregatorTrack track) async {
    final api = ref.read(webAggregatorApiProvider);
    if (api == null || !api.isConfigured) return;
    final key = track.uniqueKey;
    if (_busyKeys.contains(key)) return;
    final list = List<AggregatorTrack>.of(_session.results);
    final startIdx = list.indexWhere((e) => e.uniqueKey == key);
    if (startIdx < 0) return;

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
                await api.resolve(item);
            session.resolvedCache[item.uniqueKey] = hit;
            return hit.url;
          },
        ),
    ];

    setState(() {
      _busyKeys.add(key);
      session.rowStatus[key] = context.tr('正在解析免登录直链…');
    });
    try {
      await player.playStreamQueue(queueItems, startIndex: startIdx);
      final hit = session.resolvedCache[key];
      if (!mounted) return;
      if (hit != null) {
        setState(() {
          session.rowStatus[key] =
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
        setState(() => _busyKeys.remove(key));
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final colors = YxColors.of(context);
    final api = ref.watch(webAggregatorApiProvider);
    final configured = api != null && api.isConfigured;

    return Scaffold(
      appBar: widget.embedded ? null : AppBar(title: Text(context.tr('在线搜歌'))),
      body: Column(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 12, 16, 6),
            child: Row(
              children: [
                Expanded(
                  child: TextField(
                    controller: _searchCtrl,
                    enabled: configured,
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
                  onPressed: (!configured || _searching) ? null : _runSearch,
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
                for (final src in _supportedSources)
                  FilterChip(
                    label: Text(_sourceLabel(context, src)),
                    selected: _session.sources.contains(src),
                    visualDensity: VisualDensity.compact,
                    onSelected: (v) {
                      setState(() {
                        if (v) {
                          _session.sources.add(src);
                        } else if (_session.sources.length > 1) {
                          _session.sources.remove(src);
                        }
                      });
                    },
                  ),
              ],
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 2, 16, 8),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  configured
                      ? context.tr('使用公开聚合接口，无需登录 QQ；不发送任何账号凭证。若某源失效可取消勾选。')
                      : context.tr('请先配置 Cloudflare Worker 服务地址'),
                  style: Theme.of(context).textTheme.bodySmall?.copyWith(
                        color:
                            configured ? colors.textSecondary : colors.warning,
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
                          decoration: const InputDecoration(
                            hintText: 'https://yinxia-oauth.xxx.workers.dev',
                            isDense: true,
                            border: OutlineInputBorder(),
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
                    ? Center(
                        child: Padding(
                          padding: const EdgeInsets.all(24),
                          child: Text(
                            _session.error!,
                            style: TextStyle(color: colors.primary),
                          ),
                        ),
                      )
                    : _session.results.isEmpty
                        ? Center(
                            child: Text(
                              context.tr('输入关键词搜索即可直接试听或下载'),
                              style: TextStyle(color: colors.textSecondary),
                            ),
                          )
                        : ListView.separated(
                            itemCount: _session.results.length,
                            separatorBuilder: (_, __) =>
                                const Divider(height: 1),
                            itemBuilder: (context, index) {
                              final t = _session.results[index];
                              final key = t.uniqueKey;
                              final status = _session.rowStatus[key];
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
                                        const LinearProgressIndicator(),
                                      ],
                                    ],
                                  ),
                                  trailing: IconButton(
                                    tooltip: context.tr('试听'),
                                    icon: const Icon(Icons.play_arrow_rounded),
                                    onPressed: busy ? null : () => _preview(t),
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
