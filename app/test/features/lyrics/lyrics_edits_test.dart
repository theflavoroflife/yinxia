// §6.2「改歌词」的存取：覆盖层（数据目录里的 `<曲目 id>.lrc`）、编辑器里
// 最初放什么文本、保存到哪、恢复 / 删除。不碰核心——解析用一个够用的替身
// （只认带时间戳的行）；真核心那一条「盖在最前」在 lyrics_providers_test。
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:yinxia/core/ffi/core_client.dart';
import 'package:yinxia/core/models/library.dart';
import 'package:yinxia/core/models/lyrics.dart';
import 'package:yinxia/core/models/track.dart';
import 'package:yinxia/features/library/data/library_repository.dart';
import 'package:yinxia/features/lyrics/lyrics_edits.dart';
import 'package:yinxia/features/lyrics/lyrics_sidecar.dart';

import '../../core_test_util.dart' show deleteTempDir;
import 'fakes.dart';

/// 不碰核心的解析：带 `[分:秒.厘秒]` 的行才算歌词，别的行（ID 标签、空
/// 行、纯文字）都不算——正好用来验「一行歌词都解不出来的不收」。
class _FakeRepo extends LibraryRepository {
  _FakeRepo() : super(_NoCore());

  static final _line = RegExp(r'^\[\d+:\d+(?:[.:]\d+)?\](.*)$');

  @override
  Future<Lyrics> parseLyrics({
    required String text,
    String translation = '',
    String transliteration = '',
    String source = 'online',
  }) async {
    final lines = <LyricLine>[];
    for (final line in text.split('\n')) {
      final m = _line.firstMatch(line.trim());
      if (m != null) {
        lines.add(LyricLine(timeMs: 1000, text: m.group(1)!.trim()));
      }
    }
    return Lyrics(source: source, synced: lines.isNotEmpty, lines: lines);
  }
}

class _NoCore implements CoreClient {
  @override
  dynamic noSuchMethod(Invocation invocation) => throw UnimplementedError();
}

/// 现在显示着的一份歌词（内嵌 / 在线的那种，没有原文可拿）。
const _current = Lyrics(source: 'embedded', synced: true, lines: [
  LyricLine(timeMs: 1000, text: 'Hello'),
  LyricLine(timeMs: 3000, text: 'world'),
]);

/// 根 r1 下的那首歌（`Adele/01 Hello.flac`，文件本身不用真有）。
Track _song() => fakeTrack(rootId: 'r1');

List<LibraryRoot> _roots(String rootPath) => [fakeRoot(rootPath)];

const _remoteRoot = LibraryRoot(
  id: 'r1',
  path: '',
  enabled: true,
  addedAt: 0,
  trackCount: 1,
  kind: 'webdav',
  accountId: 'a1',
);

void main() {
  late Directory dir;
  late String music;
  late String data;
  late LyricsEditStore store;

  String p(String base, List<String> parts) =>
      [base, ...parts].join(Platform.pathSeparator);

  setUp(() {
    dir = Directory.systemTemp.createTempSync('yx-lyrics-edits-');
    music = p(dir.path, ['music']);
    Directory(music).createSync();
    data = p(dir.path, ['data']);
    store = LyricsEditStore(data);
  });

  tearDown(() => deleteTempDir(dir));

  /// 歌曲旁边那份 .lrc（先要把 `Adele/` 建出来）。
  File sidecar() {
    Directory(p(music, ['Adele'])).createSync(recursive: true);
    return File(p(music, ['Adele', '01 Hello.lrc']));
  }

  group('覆盖层', () {
    test('写进去、读回来是原文；一首歌一个文件，id 里别的字符换成下划线', () async {
      const text = '[00:01.00]第一句\n[00:03.00]第二句\n';
      await store.write('a/b:c', text);
      expect(await store.read('a/b:c'), text);
      expect(LyricsEditStore.fileNameOf('a/b:c'), 'a_b_c');
      // 这个用例里的 store 直接指着 data 目录；真装配时指到 <数据目录>/lyrics/edits。
      expect(
        Directory(data).listSync().map((e) => e.uri.pathSegments.last).toList(),
        ['a_b_c.lrc'], // 不留 .tmp
      );
    });

    test('没有的读回 null；删了就没了；删不存在的也不报错', () async {
      expect(await store.read('t1'), isNull);
      await store.write('t1', 'x');
      await store.remove('t1');
      expect(await store.read('t1'), isNull);
      await store.remove('t1'); // 再删一次
    });

    test('数据目录拿不到时的空实现：读不到、删不掉、写会报错', () async {
      const disabled = LyricsEditStore.disabled;
      expect(await disabled.read('t1'), isNull);
      await disabled.remove('t1');
      await expectLater(disabled.write('t1', 'x'), throwsStateError);
    });

    test('太大的一份当没有（和核心读 .lrc 的上限一样）', () async {
      await store.write('t1', 'x');
      File(p(store.dir, ['t1.lrc']))
          .writeAsStringSync('x' * (kMaxLyricsTextBytes + 1));
      expect(await store.read('t1'), isNull);
    });
  });

  group('存哪儿', () {
    test('桌面上的本机曲目 → 歌曲旁边', () {
      expect(
        lyricsEditTargetFor(_song(), _roots(music)),
        LyricsEditTarget.beside,
      );
    });

    test('远程音乐源上的、根已经不在列表里的 → 音匣里', () {
      expect(lyricsEditTargetFor(_song(), const [_remoteRoot]),
          LyricsEditTarget.inAppData);
      expect(
          lyricsEditTargetFor(_song(), const []), LyricsEditTarget.inAppData);
    });
  });

  group('编辑器里最初放什么', () {
    Future<LyricsEditStart> load({
      Lyrics current = _current,
      LyricsEditTarget target = LyricsEditTarget.beside,
    }) =>
        loadLyricsEdit(
          track: _song(),
          roots: _roots(music),
          current: current,
          store: store,
          target: target,
        );

    test('什么都没有 → 空白', () async {
      final start = await load(current: Lyrics.none);
      expect(start.text, '');
      expect(start.hasFile, isFalse);
      expect(start.fromFile, isFalse);
      expect(start.hasOverlay, isFalse);
    });

    test('歌曲旁边有 UTF-8 的 .lrc → 用原文：标签留着、换行统一', () async {
      sidecar().writeAsStringSync('[ti:Hello]\r\n[00:01.00]local line\r\n');
      final start = await load();
      expect(start.text, '[ti:Hello]\n[00:01.00]local line\n');
      expect(start.hasFile, isTrue);
      expect(start.fromFile, isTrue);
    });

    test('原文带着 BOM 也去掉', () async {
      sidecar()
          .writeAsStringSync('${String.fromCharCode(0xfeff)}[00:01.00]x\n');
      final start = await load();
      expect(start.text, '[00:01.00]x\n');
      expect(start.fromFile, isTrue);
    });

    test('歌曲旁边那份不是 UTF-8（GBK）→ 用现在显示的歌词重新拼，不算「从文件来的」', () async {
      sidecar().writeAsBytesSync([
        ...ascii.encode('[00:01.00]'),
        0xC4, 0xE3, 0xBA, 0xC3, // 「你好」的 GBK
        0x0A,
      ]);
      final start = await load();
      expect(start.text, toLrcText(_current));
      expect(start.hasFile, isTrue);
      expect(start.fromFile, isFalse); // 保存前要先问「覆盖已有的歌词？」
    });

    test('歌曲旁边没有 .lrc（内嵌 / 在线歌词）→ 现在这份重新拼成 LRC', () async {
      final start = await load();
      expect(start.text, '[00:01.00]Hello\n[00:03.00]world\n');
      expect(start.hasFile, isFalse);
    });

    test('音匣里已经有一份 → 用它，哪怕歌曲旁边也有 .lrc', () async {
      sidecar().writeAsStringSync('[00:01.00]in the file\n');
      await store.write('t1', '[00:01.00]in the app\n');
      final start = await load();
      expect(start.text, '[00:01.00]in the app\n');
      expect(start.hasOverlay, isTrue);
      expect(start.hasFile, isTrue);
      expect(start.fromFile, isFalse);
    });

    test('存进音匣的（手机 / 远程）：不看歌曲旁边的文件', () async {
      sidecar().writeAsStringSync('[00:01.00]in the file\n');
      final start = await load(target: LyricsEditTarget.inAppData);
      expect(start.text, toLrcText(_current));
      expect(start.hasFile, isFalse);
    });
  });

  group('保存', () {
    Future<LyricsEditSaved> save(
      String text, {
      LyricsEditTarget target = LyricsEditTarget.beside,
      List<LibraryRoot>? roots,
    }) =>
        saveLyricsEdit(
          track: _song(),
          roots: roots ?? _roots(music),
          repo: _FakeRepo(),
          store: store,
          target: target,
          text: text,
        );

    test('空的、只有空白的、解不出歌词的不收，原因给用户看', () async {
      await expectLater(save(''), throwsA(isA<LyricsEditRejected>()));
      await expectLater(save(' \n\t\n'), throwsA(isA<LyricsEditRejected>()));
      await expectLater(
        save('[ti:只有标签]\n'),
        throwsA(
          isA<LyricsEditRejected>()
              .having((e) => e.message, 'message', contains('没有歌词')),
        ),
      );
      expect(File(p(music, ['Adele', '01 Hello.lrc'])).existsSync(), isFalse);
      expect(await store.read('t1'), isNull);
    });

    test('太长的不收', () async {
      final long = '[00:01.00]${'x' * kMaxLyricsTextBytes}';
      await expectLater(save(long), throwsA(isA<LyricsEditRejected>()));
    });

    test('到歌曲旁边：写回 .lrc（UTF-8、不带 BOM、去掉首尾空白），以前的覆盖层去掉', () async {
      sidecar();
      await store.write('t1', '[00:01.00]old edit\n');
      final saved = await save('  [00:01.00]新的那句\n');
      expect(saved, LyricsEditSaved.beside);
      final bytes = sidecar().readAsBytesSync();
      expect(bytes.take(3), isNot([0xEF, 0xBB, 0xBF]));
      expect(utf8.decode(bytes), '[00:01.00]新的那句');
      expect(await store.read('t1'), isNull);
    });

    test('到歌曲旁边：目录写不进去 → 存进音匣里，返回值说明存到了哪', () async {
      final saved =
          await save('[00:01.00]x\n', roots: _roots(p(music, ['没有这个目录'])));
      expect(saved, LyricsEditSaved.inAppData);
      expect(sidecar().existsSync(), isFalse);
      expect(await store.read('t1'), '[00:01.00]x');
    });

    test('进音匣：不碰歌曲旁边的文件', () async {
      sidecar().writeAsStringSync('原来那份');
      final saved =
          await save('[00:01.00]x\n', target: LyricsEditTarget.inAppData);
      expect(saved, LyricsEditSaved.inAppData);
      expect(sidecar().readAsStringSync(), '原来那份');
      expect(await store.read('t1'), '[00:01.00]x');
    });

    test('打开编辑器之后根被移除了：不往别处乱写，存进音匣里', () async {
      final saved = await save('[00:01.00]x\n', roots: const []);
      expect(saved, LyricsEditSaved.inAppData);
      expect(await store.read('t1'), '[00:01.00]x');
      expect(File(p(music, ['Adele', '01 Hello.lrc'])).existsSync(), isFalse);
    });
  });

  group('恢复 / 删除', () {
    test('恢复：丢掉覆盖层里的那一份', () async {
      await store.write('t1', '[00:01.00]x\n');
      await revertLyricsEdit(store, 't1');
      expect(await store.read('t1'), isNull);
    });

    test('删除歌曲旁边的 .lrc：只删这一个文件；没有了再删也不报错', () async {
      sidecar().writeAsStringSync('x');
      final audio = File(p(music, ['Adele', '01 Hello.flac']))
        ..writeAsStringSync('audio');
      await deleteLyricsBesideTrack(track: _song(), roots: _roots(music));
      expect(sidecar().existsSync(), isFalse);
      expect(audio.existsSync(), isTrue);
      await deleteLyricsBesideTrack(track: _song(), roots: _roots(music));
    });

    test('根不在列表里、或者是远程的：不碰任何东西', () async {
      sidecar().writeAsStringSync('x');
      await expectLater(
        deleteLyricsBesideTrack(track: _song(), roots: const [_remoteRoot]),
        throwsUnsupportedError,
      );
      await expectLater(
        deleteLyricsBesideTrack(track: _song(), roots: const []),
        throwsUnsupportedError,
      );
      expect(sidecar().readAsStringSync(), 'x');
    });
  });
}
