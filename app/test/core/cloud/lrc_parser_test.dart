import 'package:flutter_test/flutter_test.dart';
import 'package:yinxia/core/cloud/lrc_parser.dart';
import 'package:yinxia/core/models/lyrics.dart';

void main() {
  test('解析同步 LRC、多时间戳展开、offset 与同时间戳译文行', () {
    const raw = '''
[ti:晴天]
[offset:500]
[00:10.00][00:20.00]副歌一句
[00:10.00]Chorus line
[00:15.25]第二句
''';
    final lrc = parseLrc(raw, source: 'sidecar');
    expect(lrc.synced, isTrue);
    expect(lrc.source, 'sidecar');
    expect(lrc.lines, hasLength(4));
    expect(lrc.lines[0].timeMs, 9500);
    expect(lrc.lines[0].text, '副歌一句');
    expect(lrc.lines[0].kind, LyricKind.original);
    expect(lrc.lines[1].timeMs, 9500);
    expect(lrc.lines[1].text, 'Chorus line');
    expect(lrc.lines[1].kind, LyricKind.translation);
    expect(lrc.lines[2].timeMs, 14750);
    expect(lrc.lines[3].timeMs, 19500);
  });

  test('解析增强型逐字时间戳 <mm:ss.xx>', () {
    const raw = '[00:01.00]<00:01.00>你<00:01.50>好<00:02.00>世界';
    final lrc = parseLrc(raw);
    expect(lrc.synced, isTrue);
    expect(lrc.lines, hasLength(1));
    expect(lrc.lines.first.text, '你好世界');
    expect(lrc.lines.first.words, hasLength(3));
    expect(lrc.lines.first.words[0].timeMs, 1000);
    expect(lrc.lines.first.words[1].text, '好');
    expect(lrc.lines.first.words[2].timeMs, 2000);
  });

  test('无时间戳文本退化为静态歌词', () {
    final lrc = parseLrc('第一行\n第二行\n', source: 'online', provider: 'lrclib');
    expect(lrc.synced, isFalse);
    expect(lrc.provider, 'lrclib');
    expect(lrc.lines.map((e) => e.text).toList(), ['第一行', '第二行']);
  });
}
