// 在线歌词的候选打分：标题 / 艺术家 / 时长三条硬杠 + 版本词的加减分。
import 'package:flutter_test/flutter_test.dart';
import 'package:yinxia/features/lyrics/lyric_match.dart';

import 'fakes.dart';

const qing =
    LyricsQuery(title: '晴天', artist: '周杰伦', album: '叶惠美', durationMs: 269000);

const exact = LyricsCandidate(
    title: '晴天', artists: ['周杰伦'], album: '叶惠美', durationMs: 269000);

void main() {
  group('normalizeText', () {
    test('小写、去空白和标点，汉字假名谚文保留', () {
      expect(normalizeText('  Hello, World! '), 'helloworld');
      expect(normalizeText('晴天 (Live)'), '晴天live');
      expect(normalizeText('夜に駆ける。'), '夜に駆ける');
      expect(normalizeText('안녕하세요'), '안녕하세요');
      expect(normalizeText('…—、'), '');
    });

    test('全角字母数字转半角', () {
      expect(normalizeText('ＨＥＬＬＯ ２５'), 'hello25');
    });
  });

  group('LyricsQuery', () {
    test('关键词和缓存键都不带时长', () {
      expect(qing.keyword, '晴天 周杰伦');
      expect(const LyricsQuery(title: 'X').keyword, 'X');
      expect(qing.cacheKey, '晴天|周杰伦');
      // 同一首歌换个编码时长差一秒：还是同一个键。
      const other = LyricsQuery(
          title: ' 晴天 ', artist: '周杰伦!', album: '别的专辑', durationMs: 270000);
      expect(other.cacheKey, qing.cacheKey);
    });

    test('曲目艺术家空着时退到专辑艺术家', () {
      final track = fakeTrack(artist: '', albumArtist: '群星');
      expect(LyricsQuery.of(track).artist, '群星');
      expect(LyricsQuery.of(fakeTrack()).durationMs, 295000);
    });
  });

  group('matchScore', () {
    test('标题、艺术家、时长、专辑全对是满分', () {
      expect(matchScore(qing, exact), 8.2);
    });

    test('标题对不上直接淘汰', () {
      expect(
        matchScore(
            qing,
            const LyricsCandidate(
                title: '稻香', artists: ['周杰伦'], durationMs: 223000)),
        isNull,
      );
      // 「包含」不算：晴天故事 不是 晴天。
      expect(
        matchScore(
            qing,
            const LyricsCandidate(
                title: '晴天故事', artists: ['周杰伦'], durationMs: 269000)),
        isNull,
      );
    });

    test('艺术家对不上淘汰；对上一部分得一半', () {
      expect(
        matchScore(
            qing,
            const LyricsCandidate(
                title: '晴天', artists: ['别人'], durationMs: 269000)),
        isNull,
      );
      final duo = matchScore(
        qing,
        const LyricsCandidate(
            title: '晴天', artists: ['周杰伦', '杨瑞代'], durationMs: 269000),
      );
      expect(duo, 8.0); // 艺术家满分（其中一个是周杰伦），专辑没给
      // `A / B` 会拆成两个人，照样满分；连在一起写的只能算「包含」。
      final split = matchScore(
        qing,
        const LyricsCandidate(
            title: '晴天', artists: ['周杰伦 / Jay Chou'], durationMs: 269000),
      );
      expect(split, 8.0);
      final partial = matchScore(
        qing,
        const LyricsCandidate(
            title: '晴天', artists: ['周杰伦 Jay Chou'], durationMs: 269000),
      );
      expect(partial, lessThan(8.0));
      expect(partial, greaterThan(6));
    });

    test('时长：越近分越高，差 15 秒以上淘汰', () {
      double? score(int ms) => matchScore(
          qing, LyricsCandidate(title: '晴天', artists: ['周杰伦'], durationMs: ms));
      expect(score(269500), greaterThan(score(273000)!));
      expect(score(273000), greaterThan(score(283000)!));
      expect(score(283000), isNotNull);
      expect(score(285000), isNull);
    });

    test('带括号的版本算同一首，但排在整串相等后面', () {
      final live = matchScore(
          qing,
          const LyricsCandidate(
              title: '晴天 (Live)', artists: ['周杰伦'], durationMs: 269000));
      expect(live, isNotNull);
      expect(live!, lessThan(matchScore(qing, exact)!));
      // 本地自己就是现场版：认准同样标了现场的。
      const liveQuery = LyricsQuery(title: '晴天 (Live)', artist: '周杰伦');
      final alsoLive = matchScore(liveQuery,
          const LyricsCandidate(title: '晴天 (Live)', artists: ['周杰伦']));
      final studio = matchScore(
          liveQuery, const LyricsCandidate(title: '晴天', artists: ['周杰伦']));
      expect(alsoLive, greaterThan(studio!));
    });

    test('候选比本地多了版本词：扣分，排到正版本后面', () {
      final studio = matchScore(
          qing,
          const LyricsCandidate(
              title: '晴天', artists: ['周杰伦'], durationMs: 269000));
      final live = matchScore(
          qing,
          const LyricsCandidate(
              title: '晴天 (Live)', artists: ['周杰伦'], durationMs: 269000));
      expect(live!, lessThan(studio!));
      // 拉丁字母的版本词要整词才算：Oliver、Discover 不算。
      final oliver = matchScore(const LyricsQuery(title: 'Oliver', artist: 'A'),
          const LyricsCandidate(title: 'Oliver', artists: ['A']));
      expect(oliver, isNotNull);
      expect(
        matchScore(const LyricsQuery(title: 'Oliver', artist: 'A'),
            const LyricsCandidate(title: 'Oliver (Live)', artists: ['A'])),
        lessThan(oliver!),
      );
    });

    test('伴奏 / 纯音乐 / 卡拉 OK 直接淘汰，除非本地标题里就有', () {
      const backing = LyricsCandidate(
          title: '晴天 (伴奏)', artists: ['周杰伦'], durationMs: 269000);
      expect(matchScore(qing, backing), isNull);
      expect(
        matchScore(const LyricsQuery(title: '晴天 (伴奏)', artist: '周杰伦'), backing),
        isNotNull,
      );
    });

    test('本地没标艺术家：靠时长把关，核不了时长的不认', () {
      const unknown = LyricsQuery(title: '晴天', durationMs: 269000);
      expect(
        matchScore(
            unknown,
            const LyricsCandidate(
                title: '晴天', artists: ['周杰伦'], durationMs: 269000)),
        isNotNull,
      );
      expect(
        matchScore(
            unknown,
            const LyricsCandidate(
                title: '晴天', artists: ['周杰伦'], durationMs: 290000)),
        isNull,
      );
      expect(
        matchScore(const LyricsQuery(title: '晴天'),
            const LyricsCandidate(title: '晴天', artists: ['周杰伦'])),
        isNull,
      );
    });

    test('标题空的候选不参与', () {
      expect(matchScore(qing, const LyricsCandidate(title: '')), isNull);
      expect(matchScore(const LyricsQuery(title: '!!!'), exact), isNull);
    });

    test('无括号版本后缀（如「暗涌 MTV版」）剥离主干后可命中原版歌词，并放宽 MTV 时长容差', () {
      expect(stripTitleVersionSuffix('暗涌 MTV版'), '暗涌');
      expect(stripTitleVersionSuffix('暗涌 - 现场版'), '暗涌');
      expect(stripTitleVersionSuffix('晴天 (Live) 2011 Remastered'), '晴天');
      // 歌名本身就叫 Live 时不能剥空。
      expect(stripTitleVersionSuffix('Live'), 'Live');

      const mtvQuery = LyricsQuery(
        title: '暗涌 MTV版',
        artist: '王菲',
        durationMs: 280000,
      );
      expect(mtvQuery.cleanTitle, '暗涌');
      expect(mtvQuery.cleanKeyword, '暗涌 王菲');

      final studioHit = matchScore(
        mtvQuery,
        const LyricsCandidate(
          title: '暗涌',
          artists: ['王菲'],
          durationMs: 256000, // 差 24 秒（MTV 片头/片尾）
        ),
      );
      expect(studioHit, isNotNull);
      // 差距超过 35 秒依然淘汰，避免误匹配。
      expect(
        matchScore(
          mtvQuery,
          const LyricsCandidate(
            title: '暗涌',
            artists: ['王菲'],
            durationMs: 220000,
          ),
        ),
        isNull,
      );
    });
  });

  group('bestCandidate', () {
    test('挑分最高的那条；平分取先出现的', () {
      const items = [
        (
          'a',
          LyricsCandidate(title: '晴天', artists: ['周杰伦'], durationMs: 269000)
        ),
        ('live', LyricsCandidate(title: '晴天 (Live)', artists: ['周杰伦'])),
        (
          'b',
          LyricsCandidate(title: '晴天', artists: ['周杰伦'], durationMs: 269000)
        ),
        (
          'cover',
          LyricsCandidate(title: '晴天', artists: ['翻唱'], durationMs: 269000)
        ),
      ];
      String? pick() => bestCandidate<String>(
            [for (final i in items) i.$1],
            qing,
            (id) => items.singleWhere((i) => i.$1 == id).$2,
          );
      expect(pick(), 'a');
    });

    test('都不像返回 null', () {
      expect(
        bestCandidate<String>(
            ['x'], qing, (_) => const LyricsCandidate(title: '别的歌')),
        isNull,
      );
      expect(bestCandidate<String>(const [], qing, (_) => exact), isNull);
    });
  });

  group('splitArtistTitle', () {
    test('无艺术家标签时拆开「歌手 - 歌名」供歌词搜索与打分', () {
      expect(
        splitArtistTitle('许茹芸 - 深渊', ''),
        (title: '深渊', artist: '许茹芸'),
      );
      expect(
        splitArtistTitle('张学友 – 春风秋雨', ''),
        (title: '春风秋雨', artist: '张学友'),
      );
      expect(
        splitArtistTitle('01. 周杰伦 - 晴天', ''),
        (title: '晴天', artist: '周杰伦'),
      );
    });

    test('已有艺术家时仅在前缀匹配时剥离，不误拆正常带连字符的歌名', () {
      expect(
        splitArtistTitle('许茹芸 - 深渊', '许茹芸'),
        (title: '深渊', artist: '许茹芸'),
      );
      expect(
        splitArtistTitle('Semi-Charmed Life', ''),
        (title: 'Semi-Charmed Life', artist: ''),
      );
      expect(
        splitArtistTitle('Part I - Overture', 'Beethoven'),
        (title: 'Part I - Overture', artist: 'Beethoven'),
      );
    });
  });

  group('fallbackLyricsQueries', () {
    test('去括号并按特殊分隔符正反切分前后段，保留时长且去重', () {
      final list = fallbackLyricsQueries(const LyricsQuery(
        title: '许茹芸_深渊（电视剧插曲）',
        durationMs: 240000,
      ));
      expect(
        list.map((q) => (q.title, q.artist, q.durationMs)).toList(),
        [
          ('许茹芸_深渊', '', 240000),
          ('深渊', '许茹芸', 240000),
          ('许茹芸', '深渊', 240000),
        ],
      );
    });

    test('支持多段分隔符与括号内版本词剥离', () {
      final list = fallbackLyricsQueries(const LyricsQuery(
        title: '01-张学友-春风秋雨 (Live)',
        durationMs: 215000,
      ));
      expect(
        list.map((q) => (q.title, q.artist)).toList(),
        [
          ('01-张学友-春风秋雨', ''),
          ('春风秋雨', '张学友'),
          ('张学友', '春风秋雨'),
        ],
      );
    });
  });
}
