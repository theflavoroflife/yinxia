// AggregateSource（FR-2.4 / FR-2.7）：按优先级轮流合并、跨页会话、失败
// 隔离。底下的源是纯内存假货——这里测的是合并逻辑，不是 HTTP。
import 'package:flutter_test/flutter_test.dart';
import 'package:yinxia/features/discover/data/aggregate_source.dart';
import 'package:yinxia/features/discover/data/music_source.dart';

SourceTrack t(String source, int i) => SourceTrack(
      sourceId: source,
      remoteId: '$source-$i',
      title: '$source-$i',
      artist: '',
      album: '',
      durationMs: 0,
      streamUrl: 'https://x/$source/$i',
      downloadUrl: 'https://x/$source/$i.mp3',
    );

/// 有 [total] 条结果的假源；[failWith] 非空时每次搜索都抛它。
class FakeSource implements MusicSource {
  FakeSource(this.id, this.total, {this.failWith, this.reportTotal = true});

  @override
  final String id;
  final int total;
  final Object? failWith;
  final bool reportTotal;
  final calls = <int>[];

  @override
  String get displayName => 'Src-$id';

  @override
  Future<SearchPage> search(String query, {int offset = 0, int limit = 20}) async {
    calls.add(offset);
    if (failWith != null) throw failWith!;
    final end = offset + limit > total ? total : offset + limit;
    return SearchPage(
      items: [for (var i = offset; i < end; i++) t(id, i)],
      offset: offset,
      limit: limit,
      totalCount: reportTotal ? total : null,
    );
  }

  @override
  Future<List<SourceTrack>> browse({String? tag}) async {
    if (failWith != null) throw failWith!;
    return [for (var i = 0; i < total; i++) t(id, i)];
  }

  @override
  Future<Uri> resolveStream(SourceTrack track) async => Uri.parse(track.streamUrl);

  @override
  Future<DownloadSpec> resolveDownload(SourceTrack track, QualityTier tier) async =>
      DownloadSpec(url: '$id:${track.remoteId}', format: 'mp3');

  @override
  Future<List<SourceTrack>> tracksOf(SourceTrack track) async => [track, track];
}

List<String> ids(SearchPage p) => [for (final i in p.items) i.remoteId];

void main() {
  test('interleaves by priority, a finished source drops out', () async {
    final agg = AggregateSource([FakeSource('a', 2), FakeSource('b', 5)]);
    final page = await agg.search('q', limit: 6);
    expect(ids(page), ['a-0', 'b-0', 'a-1', 'b-1', 'b-2', 'b-3']);
    expect(page.totalCount, 7);
    expect(page.hasMore, isTrue);
  });

  test('pages continue the merged sequence without repeats', () async {
    final a = FakeSource('a', 30);
    final b = FakeSource('b', 3);
    final agg = AggregateSource([a, b]);
    final all = <String>[];
    var offset = 0;
    while (true) {
      final page = await agg.search('q', offset: offset, limit: 10);
      all.addAll(ids(page));
      offset += page.items.length;
      if (!page.hasMore) break;
    }
    expect(all, hasLength(33));
    expect(all.toSet(), hasLength(33));
    expect(all.take(6), ['a-0', 'b-0', 'a-1', 'b-1', 'a-2', 'b-2']);
    // 每个源按自己的序列整页翻：a 拉了 0/10/20，b 一页就完。
    expect(a.calls, [0, 10, 20]);
    expect(b.calls, [0]);
  });

  test('offset 0 restarts the session', () async {
    final a = FakeSource('a', 5);
    final agg = AggregateSource([a]);
    await agg.search('q', limit: 2);
    await agg.search('q', offset: 2, limit: 2);
    final again = await agg.search('q', limit: 2);
    expect(ids(again), ['a-0', 'a-1']);
  });

  test('a failing source is reported, the others still answer', () async {
    final agg = AggregateSource([
      FakeSource('a', 0, failWith: const SourceException('quota', '429')),
      FakeSource('b', 3),
    ]);
    final page = await agg.search('q');
    expect(ids(page), ['b-0', 'b-1', 'b-2']);
    expect(page.failedSources, ['Src-a']);
    expect(page.totalCount, isNull);
  });

  test('all sources failing throws the highest-priority error', () async {
    final agg = AggregateSource([
      FakeSource('a', 0, failWith: const SourceException('quota', 'a')),
      FakeSource('b', 0, failWith: const SourceException('network', 'b')),
    ]);
    expect(
        () => agg.search('q'),
        throwsA(isA<SourceException>()
            .having((e) => e.code, 'code', 'quota')));
  });

  test('unknown totals fall back to the page-full rule', () async {
    final agg = AggregateSource(
        [FakeSource('a', 3, reportTotal: false), FakeSource('b', 3)]);
    final page = await agg.search('q', limit: 4);
    expect(page.totalCount, isNull);
    expect(page.hasMore, isTrue);
  });

  test('browse interleaves and records failures', () async {
    final agg = AggregateSource([
      FakeSource('a', 2),
      FakeSource('x', 0, failWith: Exception('down')),
      FakeSource('b', 1),
    ]);
    final items = await agg.browse();
    expect([for (final i in items) i.remoteId], ['a-0', 'b-0', 'a-1']);
    expect(agg.lastBrowseFailures, ['Src-x']);
  });

  test('resolve / tracksOf are routed by sourceId', () async {
    final agg = AggregateSource([FakeSource('a', 1), FakeSource('b', 1)]);
    final spec = await agg.resolveDownload(t('b', 0), QualityTier.auto);
    expect(spec.url, 'b:b-0');
    expect(await agg.tracksOf(t('a', 0)), hasLength(2));
    expect(
        () => agg.resolveDownload(t('gone', 0), QualityTier.auto),
        throwsA(isA<SourceException>()
            .having((e) => e.code, 'code', SourceException.unconfigured)));
  });

  test('no sources: empty results, isEmpty', () async {
    final agg = AggregateSource(const []);
    expect(agg.isEmpty, isTrue);
    expect((await agg.search('q')).items, isEmpty);
    expect(await agg.browse(), isEmpty);
  });
}
