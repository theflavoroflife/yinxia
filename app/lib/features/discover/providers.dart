// 发现页（§7.2）的 Riverpod 层：曲源怎么造、搜索/浏览状态机。
//
// 和 features/library/providers.dart 的分工不同：这一层**不走 FFI**，曲源
// 是纯 Dart 的 HTTP（§6.4），所以「事件到了自动重查」那套联动在这边没有
// ——搜索结果不会因为本地库变化而失效。真正跨边界的是下载那一步：
// SourceTrack → DownloadRequest → download.enqueue（features/downloads）。
//
// clientId 的注入点在 [jamendoClientIdProvider]：运行时 --dart-define 优先
// （开发者盖配置），其次 config.json（§8.2 sources.jamendo.clientId，设置
// 页「在线曲源」卡片写）；测试里 override musicSourceProvider 整个换成
// 假 HTTP 的 JamendoSource。
library;

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:yinxia/l10n/yx_l10n.dart';

import '../../config/providers.dart';
import 'data/aggregate_source.dart';
import 'data/archive_source.dart';
import 'data/jamendo_source.dart';
import 'data/music_source.dart';
import 'data/source_http.dart';
import 'data/source_http_factory.dart';
import 'data/throttled_http.dart';

/// Jamendo clientId 的注入点。优先级：
///   1. 运行时 `--dart-define=YINXIA_JAMENDO_CLIENT_ID=xxx`（开发盖板）；
///   2. config.json `sources.jamendo.clientId`（§8.2）；
///   3. 测试里 override [musicSourceProvider]，顺带把这里绕开。
///
/// 空串 = 没配。发现页据此整块不展示（§6.4 的 unconfigured 决策：别等
/// 用户搜索了才报错）。设置页改完 config 后 invalidate 这个 provider，
/// musicSourceProvider 会跟着重建。
final jamendoClientIdProvider = Provider<String>((ref) {
  const fromEnv = String.fromEnvironment('YINXIA_JAMENDO_CLIENT_ID');
  if (fromEnv.isNotEmpty) return fromEnv;
  return ref.watch(appConfigProvider).jamendoClientId;
});

/// 拼进 User-Agent 的版本号（Jamendo 要求 UA 带上）。M9 会把版本号统一
/// 成一份（app.info / pubspec / yinxia.h 共源），在那之前先给字面量——
/// 它只影响 UA 字符串，不值得为此把 providers 层改成 async。
const kYxAppVersion = '0.1.0';

/// 曲源共用的 HTTP 出口（原生是一个连接池；经开关文件拿，design.md §23.4）。
final _ioHttpProvider = Provider<SourceHttpClient>((ref) {
  final io = createSourceHttpClient();
  ref.onDispose(() => closeSourceHttpClient(io));
  return io;
});

/// Jamendo 的 HTTP 出口：§6.4 的合规层（≤1 req/s、≤2 并发、网络错误
/// 重试一次）包在 dart:io 外面（throttled_http 的文件头）。单独一个
/// provider，不跟着 clientId 重建：设置页改一次 clientId 不该重置限速
/// 闸门（重置了等于给了一次连发的豁免）。
final sourceHttpProvider = Provider<SourceHttpClient>((ref) {
  return ThrottledSourceHttpClient(ref.watch(_ioHttpProvider));
});

/// Internet Archive 的 HTTP 出口：**另一道闸**。限速是对「这家服务器」
/// 的礼貌，两家各算各的；共用一道闸的话聚合搜索要两秒才能出第一屏。
final archiveHttpProvider = Provider<SourceHttpClient>((ref) {
  return ThrottledSourceHttpClient(ref.watch(_ioHttpProvider));
});

/// 在线歌词（design.md §6.2「在线歌词」）的 HTTP 出口，按歌词源 id 分
/// （`'qq'` / `'lrclib'`），每家一道限速闸——同 Internet Archive 那条理由，
/// 限速是对「这家服务器」的礼貌。
///
/// **由 main 启动时 override 注入**（和 coreClientProvider 同一个规矩，定义
/// 在这儿只是因为它属于曲源 HTTP 这一族）：没注入时读它就抛，
/// playback/player_providers.dart 的 lyricsProvider 接住、退回本地歌词——于是
/// 用例里的在线歌词天然是断的，不会真发请求。要测在线歌词的用例按 id 把它
/// override 成假 HTTP。
final lyricsHttpProvider = Provider.family<SourceHttpClient, String>((ref, id) {
  throw StateError('lyricsHttpProvider($id) 没有 override：main 应该在启动成功后注入。');
});

/// 发现页用的曲源：启用的曲源按优先级合成一个 [AggregateSource]
/// （FR-2.4 / FR-2.7，config.json `sources.<id>.enabled` + `sources.order`）。
/// Jamendo 开着但没配 clientId 时不参与。一个都没有时是空聚合——发现页
/// 据此显示指引（§6.4 unconfigured）。设置页改开关/顺序后 invalidate 它。
/// 测试 override 这个 provider 换成假 HTTP 的实例。
final musicSourceProvider = Provider<MusicSource>((ref) {
  final config = ref.watch(appConfigProvider);
  final clientId = ref.watch(jamendoClientIdProvider);
  final sources = <MusicSource>[];
  for (final id in config.sourceOrder) {
    if (!config.sourceEnabled(id)) continue;
    switch (id) {
      case 'jamendo':
        if (clientId.isEmpty) continue;
        sources.add(JamendoSource(
          http: ref.watch(sourceHttpProvider),
          clientId: clientId,
          appVersion: kYxAppVersion,
        ));
      case 'archive':
        sources.add(InternetArchiveSource(
          http: ref.watch(archiveHttpProvider),
          appVersion: kYxAppVersion,
        ));
    }
  }
  return AggregateSource(sources);
});

/// 发现页的风格标签（§7.2「风格标签」）。Jamendo 的 tag 是英文小写，中文
/// 只做展示；列表不追求全——八个够把「按风格逛」这个动作立起来，做成
/// 可配置列表是 P1 的事。null 表示不带 tag（源的默认推荐流）。
List<(String, String)> get kDiscoverTags => <(String, String)>[
      ('electronic', yxTr('电子')),
      ('rock', yxTr('摇滚')),
      ('pop', yxTr('流行')),
      ('jazz', yxTr('爵士')),
      ('classical', yxTr('古典')),
      ('hiphop', yxTr('嘻哈')),
      ('folk', yxTr('民谣')),
      ('soundtrack', yxTr('原声')),
    ];

// —— 搜索 + 浏览的状态机（歌曲页 TrackQueryController 的同款骨架） ——

/// 「copyWith 传 null = 真的清空」的哨兵值：只有 totalCount 用得上
/// （browse 的结果总数未知），tag/query 要么永远保持要么整体重建，不走
/// copyWith 的歧义区。
const _unset = Object();

/// 发现页查询状态。query 非空 = 搜索模式；为空 = 浏览模式（按 [tag] 逛）。
class DiscoverQueryState {
  const DiscoverQueryState({
    this.query = '',
    this.tag,
    this.items = const <SourceTrack>[],
    this.totalCount,
    this.lastPageHasMore = false,
    this.loading = false,
    this.error,
    this.failedSources = const <String>[],
  });

  final String query;

  /// 浏览模式的风格 tag；null = 源的默认推荐流。
  final String? tag;

  final List<SourceTrack> items;

  /// 搜索模式才有（Jamendo 的 results_fullcount）；浏览模式不翻页，恒 null。
  final int? totalCount;

  /// 最后一次拉到的那页的 SearchPage.hasMore（总数未知时它会看页满没满，
  /// 这层自己再算一遍就把那条判据丢了）。
  final bool lastPageHasMore;

  final bool loading;

  /// SourceException / 网络层异常。加载中/成功时为 null。
  final Object? error;

  /// 聚合曲源里这次没拿到结果的源（displayName），UI 在列表上方提一句。
  final List<String> failedSources;

  /// 浏览（browse）没有 offset 参数（§13.2 只给了 20 条），永远 false；
  /// 搜索沿用 SearchPage.hasMore 的判据。
  bool get hasMore {
    if (query.trim().isEmpty) return false;
    if (items.isEmpty) return false;
    return lastPageHasMore;
  }

  DiscoverQueryState copyWith({
    String? query,
    List<SourceTrack>? items,
    Object? totalCount = _unset,
    bool? lastPageHasMore,
    bool? loading,
    Object? error,
    List<String>? failedSources,
  }) =>
      DiscoverQueryState(
        // query 传 '' 是合法的（退出搜索回浏览），null 才是「保持」。
        query: query ?? this.query,
        tag: tag, // 不经 copyWith 修改：切 tag 走整状态重建（setTag）。
        items: items ?? this.items,
        totalCount: identical(totalCount, _unset)
            ? this.totalCount
            : totalCount as int?,
        lastPageHasMore: lastPageHasMore ?? this.lastPageHasMore,
        loading: loading ?? this.loading,
        error: error,
        failedSources: failedSources ?? this.failedSources,
      );
}

/// 发现页的查询控制器。`_request` 竞态令牌和 TrackQueryController 一个
/// 用意：慢的旧响应回来时请求号已变，直接丢弃。
class DiscoverSearchController extends StateNotifier<DiscoverQueryState> {
  DiscoverSearchController(this._source) : super(const DiscoverQueryState()) {
    // 打开页面就有内容可看：默认推荐流先拉一页（browse 不带 tag）。
    refresh();
  }

  final MusicSource _source;
  int _request = 0;

  /// 搜索词。空串/纯空白 = 退出搜索，回到浏览模式（tag 保留，清完搜索词
  /// 的结果自然回到上一个风格）。防抖在页面做（同歌曲页：Timer 是 UI
  /// 关心的事）。
  Future<void> setSearch(String raw) async {
    final q = raw.trim();
    if (q == state.query) return;
    await _load(state.copyWith(query: q));
  }

  /// 点风格标签：切浏览模式、清掉搜索词。构造整状态而不是 copyWith——
  /// 搜索结果和浏览结果是两批缓存，换模式就得整页换内容。
  Future<void> setTag(String? tag) async {
    if (tag == state.tag && state.query.isEmpty) return;
    await _load(DiscoverQueryState(tag: tag));
  }

  /// 滚动到底补一页（仅搜索模式）。
  Future<void> loadMore() async {
    if (state.loading || !state.hasMore) return;
    await _load(state, append: true);
  }

  /// 全量重查：重试按钮、出错之后回来都走它。
  Future<void> refresh() => _load(state.copyWith());

  Future<void> _load(DiscoverQueryState next, {bool append = false}) async {
    final request = ++_request;
    state = (append ? state : next).copyWith(loading: true, error: null);
    try {
      final q = next.query.trim();
      if (q.isEmpty) {
        // 浏览模式：browse 没有 offset，append 没意义，等价于整页重查。
        final items = await _source.browse(tag: next.tag);
        if (request != _request) return;
        state = next.copyWith(
            items: items,
            totalCount: null,
            lastPageHasMore: false,
            loading: false,
            failedSources: switch (_source) {
              AggregateSource s => s.lastBrowseFailures,
              _ => const <String>[],
            });
      } else {
        final page = await _source.search(
          q,
          offset: append ? state.items.length : 0,
          limit: 20,
        );
        if (request != _request) return;
        state = next.copyWith(
          items: append ? [...state.items, ...page.items] : page.items,
          totalCount: page.totalCount,
          lastPageHasMore: page.hasMore,
          loading: false,
          failedSources: page.failedSources,
        );
      }
    } on Object catch (e) {
      if (request != _request) return;
      state = (append ? state : next).copyWith(loading: false, error: e);
    }
  }
}

final discoverQueryProvider = StateNotifierProvider.autoDispose<
    DiscoverSearchController, DiscoverQueryState>(
  (ref) => DiscoverSearchController(ref.watch(musicSourceProvider)),
);
