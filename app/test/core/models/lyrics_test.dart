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
}
