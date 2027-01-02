// 公开中文榜单解析单元测试。
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:yinxia/features/discover/data/discover_charts.dart';
import 'package:yinxia/features/downloads/aggregator_models.dart';

void main() {
  test('fetchDiscoverChartTracks parses tracks and upgrades cover URL to https',
      () async {
    final tracks = await fetchDiscoverChartTracks(
      (uri, headers) async {
        expect(uri.host, 'music.163.com');
        expect(uri.queryParameters['id'], '3778678');
        return (
          statusCode: 200,
          body: jsonEncode({
            'code': 200,
            'result': {
              'name': '热歌榜',
              'tracks': [
                {
                  'id': 2163210456,
                  'name': '两难',
                  'artists': [
                    {'name': '加木'},
                  ],
                  'album': {
                    'name': '两难',
                    'picUrl': 'http://p1.music.126.net/abc.jpg',
                  },
                  'duration': 170000,
                },
              ],
            },
          }),
        );
      },
      '3778678',
    );
    expect(tracks, hasLength(1));
    final t = tracks.single;
    expect(t.source, AggregatorSource.netease);
    expect(t.id, '2163210456');
    expect(t.title, '两难');
    expect(t.artist, '加木');
    expect(t.durationSec, 170);
    expect(t.coverUrl, 'https://p1.music.126.net/abc.jpg');
  });
}
