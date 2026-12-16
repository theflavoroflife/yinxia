// 多曲源聚合（FR-2.4 接入 + FR-2.7 开关与优先级）：把几个 MusicSource 合
// 成一个，发现页只认这一个。
//
// 合并规则——**按优先级轮流取**：结果序列是「源 1 第 1 条、源 2 第 1 条、
// 源 1 第 2 条……」，某个源取完了就跳过它。不选「先放完源 1 再放源 2」：
// Jamendo 一个热门词就上万条，排第二的源永远露不了脸，开关形同虚设。
// 优先级体现在每一轮里谁先。
//
// 翻页：controller 按「已有条数」要下一页（offset = items.length），这个
// offset 是**合并后**序列里的位置，和各源自己的 offset 没有对应关系。所以
// 每个搜索词有一份会话（[_Session]）记着各源已经拉到哪、合并序列已经吐了
// 多少；offset == 0 开新会话（底下各源有自己的 24h 缓存，重开很便宜）。
//
// 失败隔离：一个源挂了不连累别的（FR-2.6）——它的名字进
// SearchPage.failedSources，UI 提一句；**全部**挂了才抛，抛第一个源的错误
// （按优先级，用户最关心的那个）。
library;

import 'package:yinxia/l10n/yx_l10n.dart';

import 'music_source.dart';

class AggregateSource implements MusicSource {
  AggregateSource(this.sources);

  /// 启用的曲源，按优先级从高到低。可以为空——发现页据此显示「没有可用
  /// 曲源」的指引（[isEmpty]）。
  final List<MusicSource> sources;

  bool get isEmpty => sources.isEmpty;

  /// 最近一次 browse 没拿到结果的源（displayName）。browse 的返回值是裸
  /// 列表放不下这个信息，controller 读这里（search 走 SearchPage）。
  List<String> get lastBrowseFailures => _lastBrowseFailures;
  List<String> _lastBrowseFailures = const [];

  final _sessions = <String, _Session>{};

  @override
  String get id => 'all';

  @override
  String get displayName => sources.map((s) => s.displayName).join(' · ');

  @override
  Future<SearchPage> search(String query,
      {int offset = 0, int limit = 20}) async {
    final keyword = query.trim();
    if (keyword.isEmpty || sources.isEmpty) {
      return SearchPage(items: const [], offset: offset, limit: limit);
    }
    final key = keyword.toLowerCase();
    var session = _sessions[key];
    if (offset == 0 || session == null || session.limit != limit) {
      session = _Session(keyword, limit, sources);
      // 只留最近几个词的会话：用户来回改关键词时旧会话就是垃圾。
      if (_sessions.length >= 8) _sessions.remove(_sessions.keys.first);
      _sessions[key] = session;
    }
    await session.fill(offset + limit);
    final failed = session.failedNames;
    if (session.merged.isEmpty && failed.length == sources.length) {
      throw session.firstError!;
    }
    final end = session.merged.length < offset + limit
        ? session.merged.length
        : offset + limit;
    return SearchPage(
      items: offset >= end ? const [] : session.merged.sublist(offset, end),
      offset: offset,
      limit: limit,
      // 合并后的总数只在每个源都报了总数时才知道；否则交给 hasMore 按
      // 「这页满没满」判断。
      totalCount: session.knownTotal,
      failedSources: failed,
    );
  }

  @override
  Future<List<SourceTrack>> browse({String? tag}) async {
    if (sources.isEmpty) return const [];
    // 并发拉（每个源各有自己的限速闸门），失败的记下名字。
    final results = await Future.wait([
      for (final s in sources)
        s.browse(tag: tag).then<Object>((v) => v, onError: (Object e) => e),
    ]);
    final lists = <List<SourceTrack>>[];
    final failed = <String>[];
    Object? firstError;
    for (var i = 0; i < sources.length; i++) {
      final r = results[i];
      if (r is List<SourceTrack>) {
        lists.add(r);
      } else {
        failed.add(sources[i].displayName);
        firstError ??= r;
      }
    }
    _lastBrowseFailures = failed;
    if (lists.isEmpty) throw firstError!;
    return _interleave(lists);
  }

  @override
  Future<Uri> resolveStream(SourceTrack track) =>
      _owner(track).resolveStream(track);

  @override
  Future<DownloadSpec> resolveDownload(SourceTrack track, QualityTier tier) =>
      _owner(track).resolveDownload(track, tier);

  @override
  Future<List<SourceTrack>> tracksOf(SourceTrack track) =>
      _owner(track).tracksOf(track);

  /// 结果归哪个源管：按 sourceId 找。找不到（设置里刚把它关了，发现页
  /// 上还留着它的结果）是用户可以触发的状态，不是 bug——给句人话。
  MusicSource _owner(SourceTrack track) {
    for (final s in sources) {
      if (s.id == track.sourceId) return s;
    }
    throw SourceException(SourceException.unconfigured,
        yxTr('曲源 {id} 已在设置里关闭', {'id': track.sourceId}));
  }
}

/// 轮流合并：每轮按优先级各取一条。
List<SourceTrack> _interleave(List<List<SourceTrack>> lists) {
  final out = <SourceTrack>[];
  for (var i = 0;; i++) {
    var any = false;
    for (final l in lists) {
      if (i < l.length) {
        out.add(l[i]);
        any = true;
      }
    }
    if (!any) return out;
  }
}

/// 一个搜索词的合并状态。
class _Session {
  _Session(this.query, this.limit, List<MusicSource> sources)
      : cursors = [for (final s in sources) _Cursor(s)];

  final String query;

  /// 向各源每次要的页大小（= controller 的 limit，各源按整页翻）。
  final int limit;
  final List<_Cursor> cursors;
  final merged = <SourceTrack>[];

  /// 轮到哪个源出下一条。
  int _turn = 0;

  List<String> get failedNames => [
        for (final c in cursors)
          if (c.error != null) c.source.displayName,
      ];

  Object? get firstError {
    for (final c in cursors) {
      if (c.error != null) return c.error;
    }
    return null;
  }

  int? get knownTotal {
    var sum = 0;
    for (final c in cursors) {
      final t = c.total;
      if (t == null || c.error != null) return null;
      sum += t;
    }
    return sum;
  }

  /// 把合并序列补到至少 [want] 条（或所有源都取完）。
  ///
  /// 第一轮先把所有源的第一页**并发**拉回来：轮流合并第一条就要每个源
  /// 都有货，串行拉等于把各源的延迟加起来。之后某个源的缓冲见底才单独
  /// 补它的下一页。
  Future<void> fill(int want) async {
    await Future.wait([
      for (final c in cursors)
        if (c.needsFetch) c.fetch(query, limit),
    ]);
    while (merged.length < want) {
      if (cursors.every((c) => c.drained)) return;
      final c = cursors[_turn];
      if (c.hasBuffered) {
        merged.add(c.take());
        _turn = (_turn + 1) % cursors.length;
      } else if (c.needsFetch) {
        await c.fetch(query, limit);
        // 不前移 _turn：拉回来之后还是轮到它。
      } else {
        _turn = (_turn + 1) % cursors.length;
      }
    }
  }
}

/// 一个源在一次搜索里的进度。
class _Cursor {
  _Cursor(this.source);

  final MusicSource source;
  final buffer = <SourceTrack>[];
  int _taken = 0;

  /// 下一页向源要的 offset（源自己的序列里的位置）。
  int nextOffset = 0;
  bool exhausted = false;
  int? total;
  Object? error;

  bool get hasBuffered => _taken < buffer.length;
  bool get needsFetch => !hasBuffered && !exhausted;
  bool get drained => !hasBuffered && exhausted;

  SourceTrack take() => buffer[_taken++];

  Future<void> fetch(String query, int limit) async {
    try {
      final page = await source.search(query, offset: nextOffset, limit: limit);
      buffer.addAll(page.items);
      nextOffset += page.items.length;
      total = page.totalCount;
      if (!page.hasMore) exhausted = true;
    } on Object catch (e) {
      // 一个源出错就停掉它这次搜索（不在下一页重试——同一个词 429 了
      // 再翻页也是 429）。之前拉到的照样用。
      error = e;
      exhausted = true;
    }
  }
}
