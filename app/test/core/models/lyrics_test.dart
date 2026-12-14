// lyrics.get 的返回形状 + activeLyricRange（播放页「此刻高亮哪几行」）。
import 'package:flutter_test/flutter_test.dart';
import 'package:yinxia/core/models/lyrics.dart';

void main() {
  List<LyricLine> timed(List<int> times) =>
      [for (final t in times) LyricLine(timeMs: t, text: 'at $t')];

  group('Lyrics.fromJson', () {
    test('reads a synced result', () {
      final l = Lyrics.fromJson({
        'source': 'sidecar',
        'synced': true,
        'lines': [
          {'timeMs': 1500, 'text': 'hello'},
          {'timeMs': 3000.0, 'text': ''},
        ],
      });
      expect(l.source, 'sidecar');
      expect(l.synced, isTrue);
      expect(l.lines, hasLength(2));
      expect(l.lines[0].timeMs, 1500);
      expect(l.lines[0].text, 'hello');
      expect(l.lines[1].timeMs, 3000);
      expect(l.lines[1].text, '');
    });

    test('reads the no-lyrics result', () {
      final l = Lyrics.fromJson({'source': null, 'synced': false, 'lines': []});
      expect(l.source, isNull);
      expect(l.isEmpty, isTrue);
    });

    test('plain lines have null time', () {
      final l = Lyrics.fromJson({
        'source': 'embedded',
        'synced': false,
        'lines': [
          {'timeMs': null, 'text': 'a'},
        ],
      });
      expect(l.lines.single.timeMs, isNull);
    });
  });

  group('activeLyricRange', () {
    test('null before the first line and for empty lyrics', () {
      expect(activeLyricRange(const [], 1000), isNull);
      expect(activeLyricRange(timed([1000, 2000]), 999), isNull);
    });

    test('picks the last line that has started', () {
      final lines = timed([1000, 2000, 3000]);
      expect(activeLyricRange(lines, 1000), (start: 0, end: 1));
      expect(activeLyricRange(lines, 2999), (start: 1, end: 2));
      expect(activeLyricRange(lines, 3000), (start: 2, end: 3));
      expect(activeLyricRange(lines, 999999), (start: 2, end: 3));
    });

    test('lines sharing a timestamp light up together', () {
      final lines = timed([1000, 2000, 2000, 2000, 3000]);
      expect(activeLyricRange(lines, 2500), (start: 1, end: 4));
      expect(activeLyricRange(lines, 1500), (start: 0, end: 1));
    });

    test('unsynced lyrics never highlight', () {
      final lines = [
        const LyricLine(timeMs: null, text: 'a'),
        const LyricLine(timeMs: null, text: 'b'),
      ];
      expect(activeLyricRange(lines, 5000), isNull);
    });
  });

  group('译文 / 音译 / 逐字', () {
    test('kind defaults to original and unknown values fall back to it', () {
      final l = Lyrics.fromJson({
        'source': 'sidecar',
        'synced': true,
        'lines': [
          {'timeMs': 1000, 'text': 'Hello'},
          {'timeMs': 1000, 'text': '你好', 'kind': 'translation'},
          {'timeMs': 1000, 'text': 'Ni hao', 'kind': 'transliteration'},
          {'timeMs': 2000, 'text': 'odd', 'kind': 'something-else'},
        ],
      });
      expect(l.lines[0].kind, LyricKind.original);
      expect(l.lines[0].isOriginal, isTrue);
      expect(l.lines[1].kind, LyricKind.translation);
      expect(l.lines[1].isOriginal, isFalse);
      expect(l.lines[2].kind, LyricKind.transliteration);
      expect(l.lines[3].kind, LyricKind.original);
    });

    test('word timings are optional', () {
      final plain = LyricLine.fromJson({'timeMs': 1000, 'text': 'a'});
      expect(plain.hasWords, isFalse);

      final l = Lyrics.fromJson({
        'source': 'online',
        'synced': true,
        'lines': [
          {
            'timeMs': 1000,
            'text': 'Hello world',
            'words': [
              {'timeMs': 1000, 'text': 'Hello '},
              {'timeMs': 1500.0, 'text': 'world'},
            ],
          },
        ],
        'provider': 'qq',
        'providerName': 'QQ 音乐',
      });
      expect(l.isOnline, isTrue);
      expect(l.provider, 'qq');
      expect(l.providerName, 'QQ 音乐');
      expect(l.lines.single.hasWords, isTrue);
      expect(l.lines.single.words[1].timeMs, 1500);
      expect(l.lines.single.words[1].text, 'world');
      // 核心没给 kind / words 键时一样读得出来。
      expect(Lyrics.none.provider, isNull);
    });

    test('a group of original + translation lights up together', () {
      // 译文行的时间戳已经对齐到原文（核心做的），所以只要相等比较。
      final lines = [
        const LyricLine(timeMs: 1000, text: 'Hello'),
        const LyricLine(timeMs: 1000, text: '你好', kind: LyricKind.translation),
        const LyricLine(timeMs: 3000, text: 'World'),
      ];
      expect(activeLyricRange(lines, 2500), (start: 0, end: 2));
      expect(activeLyricRange(lines, 3500), (start: 2, end: 3));
    });
  });

  group('toLrcText', () {
    test('writes timestamps with two decimals and truncates', () {
      expect(lrcTimestamp(0), '[00:00.00]');
      expect(lrcTimestamp(65432), '[01:05.43]');
      expect(lrcTimestamp(59997), '[00:59.99]');
      expect(lrcTimestamp(-5), '[00:00.00]');
      expect(lrcTimestamp(6000000), '[100:00.00]');
    });

    test('round-trips plain, word-timed and translated lines', () {
      const lyrics = Lyrics(source: 'online', synced: true, lines: [
        LyricLine(timeMs: 1000, text: 'Hello world', words: [
          LyricWord(timeMs: 1000, text: 'Hello '),
          LyricWord(timeMs: 1500, text: 'world'),
        ]),
        LyricLine(timeMs: 1000, text: '你好世界', kind: LyricKind.translation),
        LyricLine(timeMs: 3000, text: ''),
      ]);
      expect(
        toLrcText(lyrics),
        '[00:01.00]<00:01.00>Hello <00:01.50>world\n'
        '[00:01.00]你好世界\n'
        '[00:03.00]\n',
      );
    });

    test('unsynced lyrics come out one line each without timestamps', () {
      const lyrics = Lyrics(source: 'online', synced: false, lines: [
        LyricLine(timeMs: null, text: 'first'),
        LyricLine(timeMs: null, text: 'second'),
      ]);
      expect(toLrcText(lyrics), 'first\nsecond\n');
    });
  });

  test('withProvider keeps everything else', () {
    const base = Lyrics(source: 'online', synced: true, lines: [
      LyricLine(timeMs: 1, text: 'x'),
    ]);
    final tagged = base.withProvider(id: 'lrclib', name: 'LRCLIB');
    expect(tagged.source, 'online');
    expect(tagged.lines, same(base.lines));
    expect(tagged.provider, 'lrclib');
    expect(tagged.providerName, 'LRCLIB');
  });

  group('Lyrics.toJson', () {
    test('round-trips through fromJson, word timings included', () {
      const lyrics = Lyrics(source: 'edit', synced: true, lines: [
        LyricLine(timeMs: 1500, text: 'hello world', words: [
          LyricWord(timeMs: 1500, text: 'hello '),
          LyricWord(timeMs: 2000, text: 'world'),
        ]),
        LyricLine(timeMs: 1500, text: '你好世界', kind: LyricKind.translation),
        LyricLine(timeMs: null, text: ''),
      ]);
      final json = lyrics.toJson();
      expect(json['source'], 'edit');
      expect(json['synced'], isTrue);
      final back = Lyrics.fromJson(json);
      expect(back.source, 'edit');
      expect(back.synced, isTrue);
      expect(back.lines, hasLength(3));
      expect(back.lines[0].words.map((w) => w.text), ['hello ', 'world']);
      expect(back.lines[0].words[1].timeMs, 2000);
      expect(back.lines[1].kind, LyricKind.translation);
      expect(back.lines[2].timeMs, isNull);
      expect(back.lines[2].hasWords, isFalse);
    });

    test('no lyrics is {source: null, synced: false, lines: []}', () {
      expect(Lyrics.none.toJson(), {
        'source': null,
        'synced': false,
        'lines': [],
        'provider': null,
        'providerName': null,
      });
    });
  });
}
