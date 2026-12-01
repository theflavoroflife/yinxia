// 在线歌词「保存到歌曲旁边」：路径怎么拼、写什么、已存在时不覆盖。
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:yinxia/core/models/lyrics.dart';
import 'package:yinxia/features/lyrics/lyrics_sidecar.dart';

import 'fakes.dart';

void main() {
  const lyrics = Lyrics(source: 'online', synced: true, lines: [
    LyricLine(timeMs: 1000, text: 'Hello'),
    LyricLine(timeMs: 1000, text: '你好', kind: LyricKind.translation),
  ]);

  test('sidecarPathFor：换扩展名，没有扩展名就直接加', () {
    expect(sidecarPathFor(r'C:\Music\A\01. Hello.flac'),
        r'C:\Music\A\01. Hello.lrc');
    expect(sidecarPathFor('/music/a/song.mp3'), '/music/a/song.lrc');
    expect(sidecarPathFor('/music/a/song'), '/music/a/song.lrc');
    // 目录名里带点不算扩展名。
    expect(sidecarPathFor('/music/v1.2/song'), '/music/v1.2/song.lrc');
    expect(sidecarPathFor(r'D:\x.y\z.wav'), r'D:\x.y\z.lrc');
  });

  group('saveLyricsBesideTrack', () {
    late Directory dir;
    setUp(
        () => dir = Directory.systemTemp.createTempSync('yx-lyrics-sidecar-'));

    tearDown(() => dir.deleteSync(recursive: true));

    Future<File> save({bool overwrite = false}) async {
      final track = fakeTrack(path: 'Adele/01 Hello.flac');
      Directory('${dir.path}${Platform.pathSeparator}Adele').createSync();
      return saveLyricsBesideTrack(
          track: track,
          roots: [fakeRoot(dir.path)],
          lyrics: lyrics,
          overwrite: overwrite);
    }

    test('写出 UTF-8 的同名 .lrc，内容是能读回来的 LRC', () async {
      final file = await save();
      // absoluteTrackPath 用 '/' 接相对路径：Windows 上是混合分隔符，照样能开。
      final slash = file.path.replaceAll('\\', '/');
      expect(slash, '${dir.path.replaceAll('\\', '/')}/Adele/01 Hello.lrc');
      expect(file.readAsStringSync(), '[00:01.00]Hello\n[00:01.00]你好\n');
      // 不带 BOM。
      expect(file.readAsBytesSync().take(3), isNot([0xEF, 0xBB, 0xBF]));
    });

    test('已经有了：默认不覆盖，点明要覆盖才覆盖', () async {
      final existing = await save();
      existing.writeAsStringSync('原来那份');
      await expectLater(save(), throwsA(isA<LyricsSidecarExists>()));
      expect(existing.readAsStringSync(), '原来那份');

      await save(overwrite: true);
      expect(existing.readAsStringSync(), '[00:01.00]Hello\n[00:01.00]你好\n');
    });
  });
}
