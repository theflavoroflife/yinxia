// 在线歌词的调度：缓存 → 轮着问各家 → 解析。缓存用内存的、解析用不碰核心的；
// 末尾一组对着真核心，把 `lyrics.parse` 和「假 HTTP → QQ → 缓存 → 核心解析」
// 整条链接通。
import 'package:flutter_test/flutter_test.dart';
import 'package:yinxia/core/models/lyrics.dart';
import 'package:yinxia/features/discover/data/source_http.dart';
import 'package:yinxia/features/library/data/library_repository.dart';
import 'package:yinxia/features/lyrics/lyric_match.dart';
import 'package:yinxia/features/lyrics/lyrics_service.dart';
import 'package:yinxia/features/lyrics/online_lyrics.dart';
import 'package:yinxia/features/lyrics/qq_source.dart';

import '../../core_test_util.dart';
import 'fakes.dart';

final query = LyricsQuery.of(fakeTrack());

/// 按顺序吐预设响应的 HTTP（QQ 的搜索 + 取词各一条）。
class _FakeHttp implements SourceHttpClient {
  _FakeHttp(this.bodies);

  final List<String> bodies;
  final requests = <Uri>[];

  @override
  Future<SourceHttpResponse> get(Uri url,
      {Map<String, String>? headers}) async {
    requests.add(url);
    return SourceHttpResponse(status: 200, body: bodies.removeAt(0));
  }
}

void main() {
  late MemoryLyricsCache cache;

  setUp(() => cache = MemoryLyricsCache());

  OnlineLyricsService service(
    List<OnlineLyricsProvider> providers, {
    Future<Lyrics> Function(OnlineLyrics raw)? parse,
  }) =>
      OnlineLyricsService(
          cache: cache, providers: providers, parse: parse ?? simpleParse);

  group('缓存', () {
    test('缓存里有就不再问任何人', () async {
      await cache.writeHit(query.cacheKey,
          durationMs: query.durationMs, lyrics: onlineText(kFakeLrc));
      final provider =
          FakeLyricsProvider((_) async => onlineText('should not be asked'));
      var parsed = 0;

      final found = await service([provider], parse: (raw) {
        parsed++;
        return simpleParse(raw);
      }).lookup(query);

      expect(found?.lines.first.text, 'Hello');
      expect(provider.calls, isEmpty);
      expect(parsed, 1);
    });

    test('缓存里记的是「没有」：直接回 null', () async {
      await cache.writeMiss(query.cacheKey, durationMs: query.durationMs);
      final provider = FakeLyricsProvider((_) async => onlineText(kFakeLrc));
      expect(await service([provider]).lookup(query), isNull);
      expect(provider.calls, isEmpty);
    });

    test('refresh 跳过缓存并重写', () async {
      await cache.writeMiss(query.cacheKey, durationMs: query.durationMs);
      final provider = FakeLyricsProvider((_) async => onlineText(kFakeLrc));

      final found = await service([provider]).lookup(query, refresh: true);

      expect(found?.synced, isTrue);
      expect(provider.calls, hasLength(1));
      expect(cache.entries[query.cacheKey]?.miss, isFalse);
    });

    test('缓存里的文本现在解不动了：当没有，重新去问', () async {
      await cache.writeHit(query.cacheKey,
          durationMs: query.durationMs, lyrics: onlineText('broken'));
      final provider = FakeLyricsProvider((_) async => onlineText(kFakeLrc));
      var broke = 0;
      final found = await service([provider], parse: (raw) async {
        if (raw.text == 'broken') {
          broke++;
          throw StateError('解析器不认了');
        }
        return simpleParse(raw);
      }).lookup(query);
      expect(broke, 1);
      expect(provider.calls, hasLength(1));
      expect(found?.synced, isTrue);
    });
  });

  group('轮着问', () {
    test('按顺序问，谁先给出带时间轴的用谁，后面的不再问', () async {
      final first = FakeLyricsProvider((_) async => null, id: 'first');
      final second =
          FakeLyricsProvider((_) async => onlineText(kFakeLrc), id: 'second');
      final third =
          FakeLyricsProvider((_) async => onlineText(kFakeLrc), id: 'third');

      final found = await service([first, second, third]).lookup(query);

      expect(found?.provider, 'second');
      expect(first.calls, hasLength(1));
      expect(second.calls, hasLength(1));
      expect(third.calls, isEmpty);
    });

    test('前一家只有纯文本：先攥着，后面有带时间轴的就盖过它', () async {
      final plain = FakeLyricsProvider((_) async => onlineText('just words\n'),
          id: 'plain');
      final synced =
          FakeLyricsProvider((_) async => onlineText(kFakeLrc), id: 'synced');

      final found = await service([plain, synced]).lookup(query);

      expect(found?.provider, 'synced');
      expect(found?.synced, isTrue);
      expect(cache.entries[query.cacheKey]?.lyrics?.provider, 'synced');
    });

    test('都只有纯文本：拿第一份垫底，也进缓存', () async {
      final plain = FakeLyricsProvider((_) async => onlineText('just words\n'),
          id: 'plain');
      final none = FakeLyricsProvider((_) async => null, id: 'none');

      final found = await service([plain, none]).lookup(query);

      expect(found?.synced, isFalse);
      expect(found?.lines.single.text, 'just words');
      expect(cache.entries[query.cacheKey]?.miss, isFalse);
    });

    test('每家都说明确没有：记一笔负缓存', () async {
      final a = FakeLyricsProvider((_) async => null);
      final b = FakeLyricsProvider((_) async => null);

      expect(await service([a, b]).lookup(query), isNull);

      expect(cache.entries[query.cacheKey]?.miss, isTrue);
      expect(cache.entries[query.cacheKey]?.durationMs, query.durationMs);
    });

    test('有一家没问成（断网）：换下一家；都没找到时不记负缓存', () async {
      final down = FakeLyricsProvider(
          (_) async => throw const SourceHttpException('网络错误'));
      final none = FakeLyricsProvider((_) async => null);

      expect(await service([down, none]).lookup(query), isNull);
      expect(cache.entries, isEmpty); // down 可能其实有：下次接着问
      expect(none.calls, hasLength(1));

      // 但后面的那家给出了就照用。
      final has = FakeLyricsProvider((_) async => onlineText(kFakeLrc));
      final found = await service([down, has]).lookup(query);
      expect(found?.synced, isTrue);
    });

    test('某家给的文本解不出东西：当它没给', () async {
      final empty = FakeLyricsProvider((_) async => onlineText(''));
      final good = FakeLyricsProvider((_) async => onlineText(kFakeLrc));
      final found = await service([empty, good]).lookup(query);
      expect(found?.synced, isTrue);
    });

    test('一家都没启用：直接 null，也不写缓存', () async {
      expect(await service(const []).lookup(query), isNull);
      expect(cache.entries, isEmpty);
      await service(const []).forget(query); // 空壳上也不炸
    });
  });

  group('换一条', () {
    test('把各家搜到的列出来：像的排前面，自动匹配不认的排最后', () async {
      final first = FakeLyricsProvider(
        (_) async => null,
        list: [
          fakeCandidate('别的歌', artist: '别人'), // 标题对不上：不认
          fakeCandidate('Hello (Live)'), // 主干对得上，版本词扣分
          fakeCandidate('Hello'),
        ],
      );
      // 和 first 的「Hello」一样像：平分按来的先后，排在它后面。
      const secondHit = OnlineLyricsCandidate(
        title: 'Hello',
        key: 'second-hit',
        artists: ['Adele'],
        album: '25',
        durationMs: 295000,
        provider: 'second',
        providerName: '第二家',
      );
      final second = FakeLyricsProvider((_) async => null,
          id: 'second', list: [secondHit]);

      final hits = await service([first, second]).candidates(query);

      expect(hits.map((h) => h.candidate.key),
          ['Hello', 'second-hit', 'Hello (Live)', '别的歌']);
      expect(hits.map((h) => h.candidate.provider),
          ['fake', 'second', 'fake', 'fake']);
      expect(hits[0].score, hits[1].score);
      expect(hits[1].score, greaterThan(hits[2].score!));
      expect(hits.last.score, isNull);
      expect(first.searches, 1);
      expect(second.searches, 1);
    });

    test('有一家没问成（断网）：跳过它，别家的照给', () async {
      final down = FakeLyricsProvider((_) async => null,
          onSearch: (_) async => throw const SourceHttpException('网络错误'));
      final up =
          FakeLyricsProvider((_) async => null, list: [fakeCandidate('Hello')]);

      final hits = await service([down, up]).candidates(query);

      expect(hits.map((h) => h.candidate.title), ['Hello']);
    });

    test('都没问成（断网）：抛网络错误，不当成「没有」', () async {
      final down = FakeLyricsProvider((_) async => null,
          onSearch: (_) async => throw const SourceHttpException('网络错误'));
      await expectLater(service([down]).candidates(query),
          throwsA(isA<SourceHttpException>()));
    });

    test('一家都没启用：空列表', () async {
      expect(await service(const []).candidates(query), isEmpty);
    });

    /// 搜到两条（Hello、Hello (Live)——后者差一个版本词，分低一点）。自动匹配
    /// 挑分高的第一条；手选第二条拿到别的词。
    OnlineLyricsService twoCandidates({
      required Future<OnlineLyrics?> Function(OnlineLyricsCandidate) onFetch,
    }) =>
        service([
          FakeLyricsProvider(
            (_) async => onlineText(kFakeLrc, candidateKey: 'Hello'),
            list: [fakeCandidate('Hello'), fakeCandidate('Hello (Live)')],
            onFetch: onFetch,
          ),
        ]);

    final liveWords =
        Future<OnlineLyrics?>.value(onlineText('[00:01.00]the right one\n'));

    test('选一条：取词、解析，记进缓存并标成手选；之后 lookup 走缓存不再搜', () async {
      final services = twoCandidates(
          onFetch: (c) async =>
              c.key == 'Hello (Live)' ? await liveWords : onlineText(kFakeLrc));
      // 先让自动匹配挑一次：两条里取先出现的那条，不带手选标记。
      final auto = await services.lookup(query);
      expect(auto?.lines.first.text, 'Hello');
      expect(auto?.manual, isFalse);

      final hits = await services.candidates(query);
      final chosen = await services.choose(query, hits[1]);

      expect(chosen?.lines.single.text, 'the right one');
      expect(chosen?.manual, isTrue);
      expect(chosen?.refKey, 'fake:Hello (Live)');
      final entry = cache.entries[query.cacheKey];
      expect(entry?.miss, isFalse);
      expect(entry?.lyrics?.manual, isTrue);
      expect(entry?.lyrics?.candidateKey, 'Hello (Live)');
    });

    test('手选之后 lookup 走缓存：不搜也不问', () async {
      final services = twoCandidates(onFetch: (_) => liveWords);
      final hits = await services.candidates(query);
      await services.choose(query, hits[1]);

      final again = await services.lookup(query);

      expect(again?.lines.single.text, 'the right one');
      expect(again?.manual, isTrue);
      final provider = services.providers.single as FakeLyricsProvider;
      expect(provider.calls, isEmpty);
      expect(provider.searches, 1); // 只为列表搜过那一次
    });

    test('选中的盖掉原来的「没找到」', () async {
      await cache.writeMiss(query.cacheKey, durationMs: query.durationMs);
      final services = twoCandidates(onFetch: (_) => liveWords);
      final hits = await services.candidates(query);
      await services.choose(query, hits[1]);

      expect(cache.entries[query.cacheKey]?.miss, isFalse);
      // 原先记着「没有」的那一键，现在读出来是选中的那份。
      expect(
          (await services.lookup(query))?.lines.single.text, 'the right one');
    });

    test('「重新搜索」（forget）之后回到自动匹配', () async {
      final services = twoCandidates(onFetch: (_) => liveWords);
      await services.choose(query, (await services.candidates(query))[1]);

      await services.forget(query);
      final again = await services.lookup(query);

      expect(again?.lines.first.text, 'Hello');
      expect(again?.manual, isFalse);
      expect(cache.entries[query.cacheKey]?.lyrics?.manual, isFalse);
    });

    test('没取到、解不出一行东西：回 null，缓存不动', () async {
      await cache.writeMiss(query.cacheKey, durationMs: query.durationMs);
      final broken = service([
        FakeLyricsProvider((_) async => null,
            list: [fakeCandidate('none'), fakeCandidate('blank')],
            onFetch: (c) async => switch (c.key) {
                  'none' => null,
                  'blank' => onlineText(''),
                  _ => onlineText(kFakeLrc),
                }),
      ]);
      for (final hit in await broken.candidates(query)) {
        expect(await broken.choose(query, hit), isNull,
            reason: hit.candidate.key);
      }
      // 取词时断网也一样。
      final cut = service([
        FakeLyricsProvider((_) async => null,
            list: [fakeCandidate('cut')],
            onFetch: (_) async => throw const SourceHttpException('网络错误')),
      ]);
      expect(await cut.choose(query, (await cut.candidates(query)).single),
          isNull);

      expect(cache.entries[query.cacheKey]?.miss, isTrue);
      expect(cache.stores, 1); // 只有 arrange 时写的那一笔
    });

    test('候选是没启用那家的：取不到', () async {
      const orphan = OnlineLyricsCandidate(
          title: 'Hello', key: 'M', provider: 'gone', providerName: '下线的那家');
      expect(
          await service(const []).choose(
              query, const LyricsCandidateHit(candidate: orphan, score: 1)),
          isNull);
      expect(cache.entries, isEmpty);
    });
  });

  group('对着真核心', skip: coreLibraryAvailable ? null : kNoCoreLibraryReason, () {
    test('lyrics.parse 经 LibraryRepository 回来的行表带 kind / words / 译文合并',
        () async {
      final f = await CoreFixture.open();
      final repo = LibraryRepository(f.core);
      final lyrics = await repo.parseLyrics(
        text: '[00:01.00]<00:01.00>Hel<00:01.50>lo\n[00:03.00]world\n',
        translation: '[00:03.00]世界\n',
      );
      expect(lyrics.source, 'online');
      expect(lyrics.synced, isTrue);
      expect(lyrics.lines.map((l) => l.text), ['Hello', 'world', '世界']);
      expect(lyrics.lines[2].kind, LyricKind.translation);
      expect(lyrics.lines[2].timeMs, 3000);
      expect(lyrics.lines[0].words.map((w) => w.text), ['Hel', 'lo']);
      expect(lyrics.lines[0].words[1].timeMs, 1500);

      // 纯文本。
      final plain = await repo.parseLyrics(text: 'just text');
      expect(plain.synced, isFalse);
      expect(plain.lines.single.timeMs, isNull);
    });

    test('整条链接通：假 HTTP → QQ → 缓存 → 核心解析，第二次走缓存', () async {
      final f = await CoreFixture.open();
      final repo = LibraryRepository(f.core);
      final http = _FakeHttp([
        '{"code":0,"data":{"song":{"list":[{"songmid":"M","songname":"Hello",'
            '"interval":295,"albumname":"25","singer":[{"name":"Adele"}]}]}}}',
        '{"code":0,"lyric":"[00:05.84]<00:05.84>Hel<00:06.00>lo\\n",'
            '"trans":"[00:05.84]你好\\n"}',
      ]);
      OnlineLyricsService build() => OnlineLyricsService(
            cache: cache,
            providers: [QqLyricsSource(http: http, appVersion: 'test')],
            parse: (raw) => repo
                .parseLyrics(
                    text: raw.text,
                    translation: raw.translation,
                    transliteration: raw.transliteration)
                .then((l) =>
                    l.withProvider(id: raw.provider, name: raw.providerName)),
          );

      final found = await build().lookup(query);
      expect(found?.provider, 'qq');
      expect(found?.providerName, 'QQ 音乐');
      expect(found?.isOnline, isTrue);
      expect(found?.lines.map((l) => l.text), ['Hello', '你好']);
      expect(found?.lines[0].words, hasLength(2));
      expect(found?.lines[1].kind, LyricKind.translation);
      expect(found?.lines[1].timeMs, 5840);

      // 再问一次：缓存命中，一个请求都不发。
      expect(http.requests, hasLength(2));
      final again = await build().lookup(query);
      expect(http.requests, hasLength(2));
      expect(again?.lines.map((l) => l.text), ['Hello', '你好']);
    });
  });
}
