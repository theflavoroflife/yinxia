// 在线歌词的磁盘缓存：真临时目录。放正缓存、放负缓存、过期、时长核对、坏文件。
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:crypto/crypto.dart';
import 'package:yinxia/features/lyrics/lyrics_cache.dart';

import 'fakes.dart';

void main() {
  late Directory dir;
  late LyricsCache cache;

  setUp(() {
    dir = Directory.systemTemp.createTempSync('yx-lyrics-cache-');
    cache = LyricsCache(dir.path);
  });

  tearDown(() => dir.deleteSync(recursive: true));

  File fileOf(String key) => File(
      '${dir.path}${Platform.pathSeparator}${sha256.convert(utf8.encode(key))}.json');

  test('没写过的键读出来是空的，也不去建目录', () async {
    expect(await cache.read('nothing'), isNull);
    expect(dir.listSync(), isEmpty);
  });

  test('正缓存写进去读出来是同一份', () async {
    final lyrics = onlineText('[00:01.00]hi', provider: 'qq', name: 'QQ 音乐');
    await cache.writeHit('k', durationMs: 269000, lyrics: lyrics);

    final entry = await cache.read('k', durationMs: 269000);
    expect(entry, isNotNull);
    expect(entry!.miss, isFalse);
    expect(entry.durationMs, 269000);
    expect(entry.fetchedAt, greaterThan(0));
    expect(entry.lyrics?.toJson(), lyrics.toJson());

    // 一个键一个文件，文件名是键的 sha256（键里有歌名，不当文件名用）。
    expect(dir.listSync(), hasLength(1));
    expect(fileOf('k').existsSync(), isTrue);
    // 存的是原始文本，不是解析结果。
    final json =
        jsonDecode(fileOf('k').readAsStringSync()) as Map<String, dynamic>;
    expect(json['lyrics']['text'], '[00:01.00]hi');
    expect(json['v'], 1);
  });

  test('负缓存：读得到 miss，过期就没了', () async {
    var now = 1000000;
    final clocked = LyricsCache(dir.path, nowMs: () => now);
    await clocked.writeMiss('k', durationMs: 269000);

    final entry = await clocked.read('k');
    expect(entry?.miss, isTrue);
    expect(entry?.lyrics, isNull);

    now += const Duration(days: 6).inMilliseconds;
    expect((await clocked.read('k'))?.miss, isTrue);

    now += const Duration(days: 2).inMilliseconds;
    expect(await clocked.read('k'), isNull);
    // 过期的顺手删掉。
    expect(dir.listSync(), isEmpty);
  });

  test('时长对不上当没缓存（同名同人的另一首歌）', () async {
    await cache.writeHit('k', durationMs: 269000, lyrics: onlineText('x'));
    expect(await cache.read('k', durationMs: 269400), isNotNull);
    expect(await cache.read('k', durationMs: 273000), isNotNull);
    expect(await cache.read('k', durationMs: 290000), isNull);
    // 这一头不知道时长就不核对。
    expect(await cache.read('k'), isNotNull);
  });

  test('坏文件、别的版本写的：都当没有', () async {
    await cache.writeHit('k', durationMs: 0, lyrics: onlineText('x'));
    fileOf('k').writeAsStringSync('{not json');
    expect(await cache.read('k'), isNull);

    fileOf('k').writeAsStringSync('{"v":99,"miss":true}');
    expect(await cache.read('k'), isNull);

    fileOf('k').writeAsStringSync('[]');
    expect(await cache.read('k'), isNull);
  });

  test('remove 删得掉；重复写以后一次为准', () async {
    await cache.writeMiss('k', durationMs: 0);
    await cache.writeHit('k', durationMs: 0, lyrics: onlineText('y'));
    expect((await cache.read('k'))?.miss, isFalse);

    await cache.remove('k');
    expect(await cache.read('k'), isNull);
    await cache.remove('k'); // 再删一次不炸
    expect(dir.listSync().whereType<File>(), isEmpty);
  });
}
