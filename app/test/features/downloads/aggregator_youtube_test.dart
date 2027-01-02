// YouTube Music（InnerTube 免登录）搜索与音频直链解析单元测试。
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:yinxia/features/downloads/aggregator_client.dart';
import 'package:yinxia/features/downloads/aggregator_models.dart';

void main() {
  test(
      'searchYoutube parses musicResponsiveListItemRenderer songs via proxyPost',
      () async {
    Uri? seenUri;
    var usedProxyPost = false;
    final client = AggregatorClient(
      get: (_, __) async => (statusCode: 500, body: ''),
      post: (_, __, ___) async => (statusCode: 500, body: ''),
      proxyPost: (uri, headers, body) async {
        usedProxyPost = true;
        seenUri = uri;
        return (
          statusCode: 200,
          body: jsonEncode({
            'contents': {
              'items': [
                {
                  'musicResponsiveListItemRenderer': {
                    'playlistItemData': {'videoId': 'qhBhus_JptA'},
                    'flexColumns': [
                      {
                        'musicResponsiveListItemFlexColumnRenderer': {
                          'text': {
                            'runs': [
                              {'text': '容易受伤的女人'},
                            ],
                          },
                        },
                      },
                      {
                        'musicResponsiveListItemFlexColumnRenderer': {
                          'text': {
                            'runs': [
                              {'text': '王菲'},
                              {'text': ' • '},
                              {'text': '最菲'},
                              {'text': ' • '},
                              {'text': '4:17'},
                            ],
                          },
                        },
                      },
                    ],
                    'thumbnail': {
                      'musicThumbnailRenderer': {
                        'thumbnail': {
                          'thumbnails': [
                            {'url': 'https://example.com/120.jpg'},
                            {'url': 'https://example.com/544.jpg'},
                          ],
                        },
                      },
                    },
                  },
                },
              ],
            },
          }),
        );
      },
    );

    final list = await client.searchYoutube('王菲 容易受伤的女人');
    expect(usedProxyPost, isTrue);
    expect(seenUri?.host, 'music.youtube.com');
    expect(list, hasLength(1));
    final t = list.single;
    expect(t.source, AggregatorSource.youtube);
    expect(t.id, 'qhBhus_JptA');
    expect(t.title, '容易受伤的女人');
    expect(t.artist, '王菲');
    expect(t.album, '最菲');
    expect(t.durationSec, 257);
    expect(t.ext, 'm4a');
    expect(t.coverUrl, 'https://example.com/544.jpg');
  });

  test(
      'resolveYoutubeUrl prefers highest-bitrate audio/mp4 and falls back to IOS',
      () async {
    final seenClients = <String>[];
    final client = AggregatorClient(
      get: (_, __) async => (statusCode: 500, body: ''),
      post: (_, __, ___) async => (statusCode: 500, body: ''),
      proxyPost: (uri, headers, body) async {
        final req = jsonDecode(body) as Map<String, dynamic>;
        final name = (req['context']['client']['clientName']) as String;
        seenClients.add(name);
        if (name == 'ANDROID') {
          return (
            statusCode: 200,
            body: jsonEncode({
              'playabilityStatus': {'status': 'LOGIN_REQUIRED'},
            }),
          );
        }
        return (
          statusCode: 200,
          body: jsonEncode({
            'playabilityStatus': {'status': 'OK'},
            'streamingData': {
              'adaptiveFormats': [
                {
                  'mimeType': 'audio/mp4; codecs="mp4a.40.5"',
                  'bitrate': 50000,
                  'contentLength': '1000',
                  'url': 'https://rr1.googlevideo.com/low.m4a',
                },
                {
                  'mimeType': 'audio/mp4; codecs="mp4a.40.2"',
                  'bitrate': 131000,
                  'contentLength': '4161701',
                  'url': 'https://rr1.googlevideo.com/high.m4a',
                },
                {
                  'mimeType': 'audio/webm; codecs="opus"',
                  'bitrate': 160000,
                  'contentLength': '4500000',
                  'url': 'https://rr1.googlevideo.com/high.webm',
                },
              ],
            },
          }),
        );
      },
    );

    final resolved = await client.resolveYoutubeUrl('qhBhus_JptA');
    expect(seenClients, ['ANDROID', 'IOS']);
    expect(resolved, isNotNull);
    expect(resolved!.url, 'https://rr1.googlevideo.com/high.m4a');
    expect(resolved.ext, 'm4a');
    expect(resolved.sizeBytes, 4161701);
    expect(resolved.via, 'youtube');
  });
}
