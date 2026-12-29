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

  test('酷狗搜索、Res 母带合并、封面回填与 CDN key/mp3Url 解析', () {
    final rows = AggregatorClient.parseKugouSearch(jsonEncode({
      'data': {
        'info': [
          {
            'songname': '晴天（翻唱）',
            'singername': '某歌手',
            'album_name': '单曲',
            'duration': 260,
            'hash': 'aaa111',
            'filesize': 4000000,
            'pay_type': 0,
            'price': 0,
            'privilege': 0,
            '320hash': 'bbb222',
            '320filesize': 10000000,
            'pay_type_320': 0,
            'price_320': 0,
            '320privilege': 0,
            'sqhash': 'ccc333',
            'sqfilesize': 30000000,
            'pay_type_sq': 0,
            'price_sq': 0,
            'sqprivilege': 0,
          },
          {
            'songname': '付费原唱',
            'singername': '周杰伦',
            'album_name': '叶惠美',
            'duration': 269,
            'hash': 'paid128',
            'filesize': 4000000,
            'pay_type': 3,
            'price': 200,
            'privilege': 8,
            'sqhash': 'paidsq',
            'sqfilesize': 31000000,
            'pay_type_sq': 3,
            'price_sq': 200,
            'sqprivilege': 8,
          },
        ],
      },
    }));
    expect(rows, hasLength(2));
    expect(rows[0].id, 'ccc333');
    expect(rows[0].ext, 'flac');
    expect(rows[1].id, 'paid128');
    expect(rows[1].ext, isEmpty);

    // Web 搜索升级免费行的 Res 母带并回填封面，不动付费行。
    final merged = AggregatorClient.mergeKugouWebMeta(
      rows,
      jsonEncode({
        'data': {
          'lists': [
            {
              'FileHash': 'AAA111',
              'SQFileHash': 'CCC333',
              'ResFileHash': 'RES999',
              'ResFileSize': 45000000,
              'Image': 'http://imge.kugou.com/stdmusic/{size}/cover.jpg',
            },
            {
              'FileHash': 'PAID128',
              'ResFileHash': 'PAIDRES',
              'ResFileSize': 50000000,
              'Image': 'http://imge.kugou.com/stdmusic/{size}/paid.jpg',
            },
          ],
        },
      }),
    );
    expect(merged[0].id, 'RES999');
    expect(merged[0].sizeBytes, 45000000);
    expect(merged[0].coverUrl, contains('/480/cover.jpg'));
    expect(merged[1].id, 'paid128');
    expect(merged[1].coverUrl, contains('/480/paid.jpg'));

    expect(AggregatorClient.kugouCdnKey('AbC'), hasLength(32));
    final cdn = AggregatorClient.parseKugouCdn(jsonEncode({
      'status': 1,
      'mp3Url': ['https://fs.kugou.com/song.flac?v=1'],
    }));
    expect(cdn?.ext, 'flac');
    expect(cdn?.via, 'kugou-cdn');
    expect(
      AggregatorClient.parseKugouCdn(jsonEncode({'status': 2, 'mp3Url': []})),
      isNull,
    );
  });
}
