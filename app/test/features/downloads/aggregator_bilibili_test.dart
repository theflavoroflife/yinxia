// Bilibili（免登录 DASH 纯音频 m4a）搜索与直链解析单元测试。
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:yinxia/features/downloads/aggregator_client.dart';
import 'package:yinxia/features/downloads/aggregator_models.dart';

void main() {
  test('searchBilibili strips html tags and normalizes protocol-relative cover',
      () async {
    final client = AggregatorClient(
      get: (uri, headers) async {
        expect(uri.host, 'api.bilibili.com');
        return (
          statusCode: 200,
          body: jsonEncode({
            'code': 0,
            'data': {
              'result': [
                {
                  'bvid': 'BV1ot4y177sk',
                  'title': '太美了！<em class="keyword">王菲</em>《容易受伤的女人》',
                  'author': '4K音乐馆',
                  'duration': '4:20',
                  'pic': '//i0.hdslb.com/bfs/archive/abc.jpg',
                },
              ],
            },
          }),
        );
      },
      post: (_, __, ___) async => (statusCode: 500, body: ''),
    );

    final list = await client.searchBilibili('王菲 容易受伤的女人');
    expect(list, hasLength(1));
    final t = list.single;
    expect(t.source, AggregatorSource.bilibili);
    expect(t.id, 'BV1ot4y177sk');
    expect(t.title, '太美了！王菲《容易受伤的女人》');
    expect(t.artist, '4K音乐馆');
    expect(t.durationSec, 260);
    expect(t.coverUrl, 'https://i0.hdslb.com/bfs/archive/abc.jpg');
  });

  test('resolveBilibiliUrl picks highest-bandwidth DASH audio', () async {
    final client = AggregatorClient(
      get: (uri, headers) async {
        if (uri.path.endsWith('/view')) {
          return (
            statusCode: 200,
            body: jsonEncode({
              'code': 0,
              'data': {'cid': 831439445},
            }),
          );
        }
        return (
          statusCode: 200,
          body: jsonEncode({
            'code': 0,
            'data': {
              'dash': {
                'audio': [
                  {
                    'id': 30216,
                    'bandwidth': 67230,
                    'baseUrl': 'https://xy.bilivideo.com/low.m4s',
                  },
                  {
                    'id': 30280,
                    'bandwidth': 192000,
                    'baseUrl': 'https://xy.bilivideo.com/high.m4s',
                  },
                ],
              },
            },
          }),
        );
      },
      post: (_, __, ___) async => (statusCode: 500, body: ''),
    );

    final resolved = await client.resolveBilibiliUrl('BV1ot4y177sk');
    expect(resolved, isNotNull);
    expect(resolved!.url, 'https://xy.bilivideo.com/high.m4s');
    expect(resolved.ext, 'm4a');
    expect(resolved.via, 'bilibili');
  });
}
