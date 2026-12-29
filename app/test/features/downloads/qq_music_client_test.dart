import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:yinxia/features/downloads/qq_music_client.dart';
import 'package:yinxia/features/downloads/qq_music_credential_store.dart';
import 'package:yinxia/features/downloads/qq_music_sign.dart';

void main() {
  group('qq_music_sign 纯 Dart 签名与 Cookie 解析', () {
    test('zzc 签名与原 Node.js vendor.js _getSecuritySign 输出逐字节一致', () {
      final payload = jsonEncode({
        'comm': {
          'ct': 24,
          'cv': 0,
          'format': 'json',
          'uin': '0',
          'platform': 'yqq.json',
          'needNewCode': 0,
        },
        'req_1': {
          'module': 'music.search.SearchCgiService',
          'method': 'DoSearchForQQMusicDesktop',
          'param': {
            'query': '晴天',
            'num_per_page': 2,
            'page_num': 1,
            'search_type': 0,
          },
        },
      });
      const nodeExactPlain =
          '{"comm": {"ct": 24, "cv": 0, "format": "json", "uin": "0", "platform": "yqq.json", "needNewCode": 0}, "req_1": {"module": "music.search.SearchCgiService", "method": "DoSearchForQQMusicDesktop", "param": {"query": "晴天", "num_per_page": 2, "page_num": 1, "search_type": 0}}}';
      expect(
        qqMusicZzcSign(nodeExactPlain),
        'zzc0522a1axsfxt6tcjqmsxhxlqhdarrzmwvoac91a074',
      );
      expect(qqMusicZzcSign(payload), startsWith('zzc'));
    });

    test(
        'cleanQqCookie / normalizeQqUin / calculateQqGtk / hasQqLoginCredential',
        () {
      const raw =
          'Cookie: uin=o012345678; qqmusic_key=Q_H_L_abc123;\r\nfoo=bar';
      final cleaned = cleanQqCookie(raw);
      expect(cleaned.startsWith('uin='), isTrue);
      expect(normalizeQqUin(cleaned), '12345678');
      expect(hasQqLoginCredential(cleaned), isTrue);
      expect(hasQqLoginCredential('foo=bar'), isFalse);
      expect(calculateQqGtk(cleaned), greaterThan(0));
    });

    test('sanitizeAudioFileName 清理非法路径字符', () {
      expect(sanitizeAudioFileName('周杰伦 / 梁心颐', '珊瑚海:Live?'),
          '周杰伦 _ 梁心颐 - 珊瑚海_Live_');
    });
  });

  group('QqMusicClient 搜歌、音质降级与歌词', () {
    test('searchSongs 解析曲目列表与音质大小', () async {
      Uri? seenUri;
      Map<String, dynamic>? seenBody;
      final client = QqMusicClient(
        post: (uri, headers, body) async {
          seenUri = uri;
          seenBody = jsonDecode(body) as Map<String, dynamic>;
          return (
            statusCode: 200,
            body: jsonEncode({
              'code': 0,
              'req_1': {
                'code': 0,
                'data': {
                  'body': {
                    'song': {
                      'list': [
                        {
                          'mid': '0039MnYb0qxYhV',
                          'title': '晴天',
                          'interval': 269,
                          'singer': [
                            {'name': '周杰伦'},
                          ],
                          'album': {'title': '叶惠美', 'mid': '000MkMni19ClKG'},
                          'file': {
                            'media_mid': '003Qui1q2u1Zho',
                            'size_flac': 55397039,
                            'size_320mp3': 10780000,
                            'size_128mp3': 4310000,
                          },
                        },
                      ],
                    },
                  },
                },
              },
            }),
          );
        },
        get: (_, __) async => (statusCode: 200, body: '{}'),
      );

      final songs = await client.searchSongs('晴天');
      expect(seenUri?.queryParameters['sign'], startsWith('zzc'));
      expect((seenBody?['comm'] as Map)['ct'], 19);
      expect(songs, hasLength(1));
      expect(songs.first.title, '晴天');
      expect(songs.first.artist, '周杰伦');
      expect(songs.first.album, '叶惠美');
      expect(songs.first.sizeFlac, 55397039);
      expect(songs.first.fileNameFor(QqAudioQuality.flac), '周杰伦 - 晴天.flac');
    });

    test('resolveDownloadUrl：FLAC 无直链时自动降级到 320k MP3', () async {
      final requestedFiles = <String>[];
      final client = QqMusicClient(
        post: (uri, headers, body) async {
          final parsed = jsonDecode(body) as Map<String, dynamic>;
          final param = (parsed['req_0'] as Map)['param'] as Map;
          final fname = (param['filename'] as List).first as String;
          requestedFiles.add(fname);
          final purl =
              fname.startsWith('M800') ? 'M800003Qui1q2u1Zho.mp3?vkey=OK' : '';
          return (
            statusCode: 200,
            body: jsonEncode({
              'req_0': {
                'code': 0,
                'data': {
                  'sip': ['http://ws.stream.qqmusic.qq.com/'],
                  'midurlinfo': [
                    {'purl': purl},
                  ],
                },
              },
            }),
          );
        },
        get: (_, __) async => (statusCode: 200, body: '{}'),
      );

      const song = QqSongResult(
        songMid: '0039MnYb0qxYhV',
        mediaMid: '003Qui1q2u1Zho',
        title: '晴天',
        artist: '周杰伦',
        album: '叶惠美',
        durationSec: 269,
        sizeFlac: 55000000,
        size320: 10000000,
        size128: 4000000,
      );
      final resolved = await client.resolveDownloadUrl(
        song,
        preferredQuality: QqAudioQuality.flac,
        cookie: 'uin=o12345; qqmusic_key=abc',
        autoDowngrade: true,
      );
      expect(requestedFiles, [
        'F000003Qui1q2u1Zho.flac',
        'M800003Qui1q2u1Zho.mp3',
      ]);
      expect(resolved.quality, QqAudioQuality.mp3320);
      expect(resolved.downgraded, isTrue);
      expect(
        resolved.url,
        'https://ws.stream.qqmusic.qq.com/M800003Qui1q2u1Zho.mp3?vkey=OK',
      );
    });

    test('resolveDownloadUrl：服务端返回 code=1000 时抛出 authRequired', () async {
      final client = QqMusicClient(
        post: (_, __, ___) async => (
          statusCode: 200,
          body: jsonEncode({
            'req_0': {'code': 1000, 'data': {}},
          }),
        ),
        get: (_, __) async => (statusCode: 200, body: '{}'),
      );

      const song = QqSongResult(
        songMid: 'm1',
        mediaMid: 'm1',
        title: '歌',
        artist: '手',
        album: '专',
        durationSec: 180,
        sizeFlac: 0,
        size320: 0,
        size128: 4000000,
      );
      expect(
        () => client.resolveDownloadUrl(
          song,
          preferredQuality: QqAudioQuality.m4a128,
          cookie: 'uin=12345; qqmusic_key=expired',
        ),
        throwsA(isA<QqApiException>()
            .having((e) => e.authRequired, 'auth', isTrue)),
      );
    });

    test('QqMusicCredentialStore 读写与清空往返', () async {
      final dir = await Directory.systemTemp.createTemp('yx-qq-cred-');
      addTearDown(() => dir.delete(recursive: true));

      final store = QqMusicCredentialStore(dataDir: dir.path);
      await store.save('Cookie: uin=o987654; qqmusic_key=xyz');
      expect(await store.load(), 'uin=o987654; qqmusic_key=xyz');
      await store.clear();
      expect(await File('${dir.path}/qq_music_cookie.json').exists(), isFalse);
    });
  });
}
