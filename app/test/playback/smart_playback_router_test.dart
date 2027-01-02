// 省 VPN 流量智能播放源路由（L1→L5）单元测试。
import 'package:flutter_test/flutter_test.dart';
import 'package:yinxia/core/models/track.dart';
import 'package:yinxia/features/downloads/aggregator_client.dart';
import 'package:yinxia/features/downloads/aggregator_models.dart';
import 'package:yinxia/playback/smart_playback_router.dart';

class _FakeAggregator extends AggregatorClient {
  _FakeAggregator({
    required this.onSearch,
    required this.onResolve,
  }) : super(
          get: (_, __) async => (statusCode: 500, body: ''),
          post: (_, __, ___) async => (statusCode: 500, body: ''),
        );

  final Future<List<AggregatorTrack>> Function(
    String keyword,
    Set<AggregatorSource> sources,
  ) onSearch;
  final Future<AggregatorResolved> Function(AggregatorTrack track) onResolve;

  @override
  Future<List<AggregatorTrack>> search(
    String keyword, {
    Set<AggregatorSource> sources = const {},
    int limitPerSource = 15,
  }) =>
      onSearch(keyword, sources);

  @override
  Future<AggregatorResolved> resolveUrl(AggregatorTrack track) =>
      onResolve(track);
}

Track _track() => Track.fromJson({
      'id': 't1',
      'rootId': 'gdrive-1',
      'path': 'song.flac',
      'title': '把悲伤留给自己',
      'artist': '陈升',
      'durationMs': 338000,
    });

void main() {
  test('pickBestDomesticMatch 排除 YouTube 与 B站，并优先选 QQ / 网易云', () {
    final t = _track();
    final picked = pickBestDomesticMatch(t, const [
      AggregatorTrack(
        source: AggregatorSource.youtube,
        id: 'yt-1',
        title: '把悲伤留给自己',
        artist: '陈升',
        durationSec: 338,
      ),
      AggregatorTrack(
        source: AggregatorSource.bilibili,
        id: 'bv-1',
        title: '把悲伤留给自己',
        artist: '陈升',
        durationSec: 338,
      ),
      AggregatorTrack(
        source: AggregatorSource.kuwo,
        id: 'kw-1',
        title: '把悲伤留给自己',
        artist: '陈升',
        durationSec: 338,
      ),
      AggregatorTrack(
        source: AggregatorSource.netease,
        id: 'ne-1',
        title: '把悲伤留给自己',
        artist: '陈升',
        durationSec: 338,
      ),
    ]);
    expect(picked?.source, AggregatorSource.netease);
  });

  test('L2 未命中时回退 L3 QQ Cookie；L2 失败标记绕过后返回 null', () async {
    var searchCalls = 0;
    final router = SmartPlaybackRouter(
      aggregator: _FakeAggregator(
        onSearch: (kw, sources) async {
          searchCalls++;
          expect(sources.contains(AggregatorSource.youtube), isFalse);
          expect(sources.contains(AggregatorSource.bilibili), isFalse);
          return const [];
        },
        onResolve: (_) async => throw UnimplementedError(),
      ),
      resolveQqCookie: (track) async => (
        url: 'https://qq-cookie.example/song.flac',
        label: 'QQ 登录',
      ),
    );

    final hit = await router.resolveDomestic(_track());
    expect(hit?.label, 'QQ 登录');
    expect(hit?.url, 'https://qq-cookie.example/song.flac');
    expect(searchCalls, 1);

    // 播放失败触发绕过 → 本次直接返回 null，供 TrackResolver 回退 L4/L5。
    expect(router.bypassOnlineForTrack('t1'), isTrue);
    final bypassed = await router.resolveDomestic(_track());
    expect(bypassed, isNull);
  });
}
