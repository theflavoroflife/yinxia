import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:yinxia/features/downloads/aggregator_client.dart';
import 'package:yinxia/features/downloads/aggregator_models.dart';

void main() {
  test('酷我搜索解析过滤异常 MINFO 并选出最高可播档位', () {
    final body = jsonEncode({
      'abslist': [
        {
          'MUSICRID': 'MUSIC_123456',
          'SONGNAME': '晴天',
          'ARTIST': '周杰伦',
          'ALBUM': '叶惠美',
          'DURATION': '269',
          'web_albumpic_short': '120/s3s94/93/211513640.jpg',
          'MINFO': 'level:ff,bitrate:2000,format:flac,size:52.83Mb;'
              'level:zp,bitrate:9000,format:mflac,size:zpMb;'
              'level:h,bitrate:128,format:mp3,size:4.1Mb',
        },
      ],
    });
    final list = AggregatorClient.parseKuwoSearch(body);
    expect(list, hasLength(1));
    expect(list.first.source, AggregatorSource.kuwo);
    expect(list.first.id, '123456');
    expect(list.first.ext, 'flac');
    expect(list.first.sizeBytes, greaterThan(50 * 1024 * 1024));
    expect(list.first.coverUrl, contains('/500/'));
  });

  test('酷我直链解析拒绝 6 秒试听音（bitrate<=1）与加密 mflac', () {
    expect(
      AggregatorClient.parseKuwoSignedUrl(jsonEncode({
        'code': 200,
        'data': {
          'url': 'https://kw.example/trial.mp3',
          'bitrate': 1,
          'format': 'mp3',
        },
      })),
      isNull,
    );
    expect(
      AggregatorClient.parseKuwoSignedUrl(jsonEncode({
        'code': 200,
        'data': {
          'url': 'https://kw.example/enc.mflac',
          'bitrate': 20501,
          'format': 'mflac',
        },
      })),
      isNull,
    );
    final ok = AggregatorClient.parseKuwoSignedUrl(jsonEncode({
      'code': 200,
      'data': {
        'url': 'https://kw.example/real.flac?x=1',
        'bitrate': 2000,
        'format': 'flac',
      },
    }));
    expect(ok?.ext, 'flac');
    expect(ok?.url, startsWith('https://kw.example/real.flac'));
  });

  test('落月 V2 搜索与点歌解析（拒绝 30s 音乐试听与错误 mid）', () {
    final search = AggregatorClient.parseVkeysSearch(jsonEncode({
      'code': 200,
      'data': [
        {
          'mid': '0039MnYb0qxYhV',
          'song': '晴天',
          'singer': '周杰伦',
          'album': '叶惠美',
          'interval': '4分29秒',
          'pay': '付费',
          'cover': 'https://y.gtimg.cn/a.jpg',
        },
      ],
    }));
    expect(search.single.durationSec, 269);

    expect(
      AggregatorClient.parseVkeysChoose(jsonEncode({
        'code': 200,
        'data': {
          'mid': '0039MnYb0qxYhV',
          'url': 'https://cdn.example/trial.mp3',
          'quality': '音乐试听',
          'size': '0.92MB',
        },
      })),
      isNull,
    );
    expect(
      AggregatorClient.parseVkeysChoose(
        jsonEncode({
          'code': 200,
          'data': {
            'mid': 'other-mid',
            'url': 'https://cdn.example/song.mp3',
            'quality': 'HQ高品质',
            'size': '10.2MB',
          },
        }),
        expectedMid: '0039MnYb0qxYhV',
      ),
      isNull,
    );
    final ok = AggregatorClient.parseVkeysChoose(
      jsonEncode({
        'code': 200,
        'data': {
          'mid': '0039MnYb0qxYhV',
          'url': 'https://cdn.example/song.flac',
          'quality': 'SQ无损',
          'size': '52.1MB',
        },
      }),
      expectedMid: '0039MnYb0qxYhV',
    );
    expect(ok?.ext, 'flac');
    expect(ok?.sizeBytes, greaterThan(50 * 1024 * 1024));
  });

  test('音乐库搜索、QQ 直链聚合与 jfjt 网易无损响应解析', () {
    final yk = AggregatorClient.parseYinyuekuSearch(jsonEncode([
      {
        'id': 186016,
        'source': 'netease',
        'name': '晴天',
        'artist': ['周杰伦'],
        'album': '叶惠美',
        'sign': 'abc123',
        'lyric_id': 186016,
      },
    ]));
    expect(yk.single.source, AggregatorSource.yinyueku);
    expect(yk.single.extra['sign'], 'abc123');

    final qqd = AggregatorClient.parseQqDirect(jsonEncode({
      'data': [
        {
          'url': 'https://isure6.stream.qqmusic.qq.com/F000abc.flac?v=1',
          'size': '52.83MB',
          'type': 'flac',
        },
      ],
    }));
    expect(qqd?.ext, 'flac');
    expect(qqd?.via, 'qq-direct');

    final jf = AggregatorClient.parseJfjt(jsonEncode({
      'status': 200,
      'data': {
        'level': 'jyeffect',
        'size': '75.62MB',
        'url': 'http://m801.music.126.net/song.flac?x=1',
      },
    }));
    expect(jf?.ext, 'flac');
    expect(jf?.via, 'jfjt');
  });

  test('QQ 官方免登录搜索与网易云免登录搜索响应解析', () {
    final qq = AggregatorClient.parseQqOfficialSearch(jsonEncode({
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
    }));
    expect(qq.single.source, AggregatorSource.qq);
    expect(qq.single.ext, 'flac');
    expect(qq.single.sizeBytes, 55397039);

    final ne = AggregatorClient.parseNeteaseSearch(jsonEncode({
      'code': 200,
      'result': {
        'songs': [
          {
            'id': 186016,
            'name': '晴天',
            'duration': 269000,
            'artists': [
              {'name': '周杰伦'},
            ],
            'album': {'name': '叶惠美'},
          },
        ],
      },
    }));
    expect(ne.single.source, AggregatorSource.netease);
    expect(ne.single.id, '186016');
    expect(ne.single.durationSec, 269);
  });
}
