// 在线搜歌同曲合并与自动换源单元测试。
import 'package:flutter_test/flutter_test.dart';
import 'package:yinxia/features/downloads/aggregator_client.dart';
import 'package:yinxia/features/downloads/aggregator_grouping.dart';
import 'package:yinxia/features/downloads/aggregator_models.dart';

void main() {
  test(
      'groupAggregatorTracks merges identical recordings within 5s and keeps Bilibili separate',
      () {
    const tNetease = AggregatorTrack(
      source: AggregatorSource.netease,
      id: 'n1',
      title: '传奇',
      artist: '王菲',
      durationSec: 296,
    );
    const tQq = AggregatorTrack(
      source: AggregatorSource.qq,
      id: 'q1',
      title: '传奇',
      artist: '王菲',
      durationSec: 298,
    );
    const tLong = AggregatorTrack(
      source: AggregatorSource.kuwo,
      id: 'k1',
      title: '传奇',
      artist: '王菲',
      durationSec: 340, // 时长差 44s，应独立保留
    );
    const tBili = AggregatorTrack(
      source: AggregatorSource.bilibili,
      id: 'BV1xx',
      title: '传奇',
      artist: '王菲',
      durationSec: 296,
    );

    final groups = groupAggregatorTracks([tNetease, tQq, tLong, tBili]);
    expect(groups, hasLength(3));
    expect(groups[0].tracks.map((t) => t.source), [
      AggregatorSource.qq,
      AggregatorSource.netease,
    ]);
    expect(groups[1].tracks.single.id, 'k1');
    expect(groups[2].tracks.single.id, 'BV1xx');
  });

  test('resolveWithFallback switches to next source when primary fails',
      () async {
    final client = AggregatorClient(
      get: (_, __) async => (statusCode: 500, body: ''),
      post: (_, __, ___) async => (statusCode: 500, body: ''),
    );
    const failing = AggregatorTrack(
      source: AggregatorSource.qq,
      id: 'q1',
      title: '传奇',
      artist: '王菲',
    );
    const working = AggregatorTrack(
      source: AggregatorSource.netease,
      id: 'n1',
      title: '传奇',
      artist: '王菲',
      directUrl: 'https://example.com/chuanqi.mp3',
    );

    final res = await resolveWithFallback(client, [failing, working]);
    expect(res.switched, isTrue);
    expect(res.track.source, AggregatorSource.netease);
    expect(res.resolved.url, 'https://example.com/chuanqi.mp3');
  });
}
