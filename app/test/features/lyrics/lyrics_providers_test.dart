// 在线歌词的装配 + lyricsProvider 的「本地 → 在线」取用顺序。真核心 + 假 HTTP：
// 这是从 ProviderContainer 一路走到 `lyrics.parse` 再回来的整条线。
import 'dart:convert';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:yinxia/config/app_config.dart';
import 'package:yinxia/config/providers.dart';
import 'package:yinxia/features/discover/data/source_http.dart';
import 'package:yinxia/features/discover/providers.dart';
import 'package:yinxia/features/library/data/library_repository.dart';
import 'package:yinxia/features/library/providers.dart';
import 'package:yinxia/features/lyrics/lyric_match.dart';
import 'package:yinxia/features/lyrics/lyrics_edits.dart';
import 'package:yinxia/features/lyrics/providers.dart';
import 'package:yinxia/core/models/lyrics.dart';
import 'package:yinxia/playback/player_providers.dart' show lyricsProvider;

import '../../core_test_util.dart';
import 'fakes.dart';

const _ok = 200;
const _notFound = SourceHttpResponse(status: 404, body: '');

/// 按请求的 URL 应答的假 HTTP（顺带记下请求）。
class _ScriptedHttp implements SourceHttpClient {
  _ScriptedHttp(this.answer);

  final SourceHttpResponse Function(Uri url) answer;
  final requests = <Uri>[];

  @override
  Future<SourceHttpResponse> get(Uri url,
      {Map<String, String>? headers}) async {
    requests.add(url);
    return answer(url);
  }
}

/// QQ 的两步：搜歌给一条时长对得上的 Hello / Adele，取词给一行。
SourceHttpResponse qqAnswer(Uri url,
    {required int durationSec, bool hit = true}) {
  if (!hit) {
    return SourceHttpResponse(
        status: _ok, body: jsonEncode({'code': 0, 'data': {}}));
  }
  if (url.path.contains('client_search_cp')) {
    return SourceHttpResponse(
      status: _ok,
      body: jsonEncode({
        'code': 0,
        'data': {
          'song': {
            'list': [
              {
                'songmid': 'M',
                'songname': 'Hello',
                'interval': durationSec,
                'albumname': '25',
                'singer': [
                  {'name': 'Adele'},
                ],
              },
            ],
          },
        },
      }),
    );
  }
  return SourceHttpResponse(
    status: _ok,
    body: jsonEncode({
      'code': 0,
      'lyric': '[00:01.00]Hello from QQ\n',
    }),
  );
}

/// 扫进库的一首歌：标签改成 Hello / Adele / 25（只改库，不写文件）。
Future<(String trackId, int durationSec)> scannedTrack(CoreFixture f,
    {bool withSidecar = false}) async {
  final music = f.sub('music');
  final sep = Platform.pathSeparator;
  writeWav('$music${sep}Hello.wav', durationMs: 3000);
  if (withSidecar) {
    File('$music${sep}Hello.lrc').writeAsStringSync('[00:01.00]local line\n');
  }
  final repo = LibraryRepository(f.core);
  await repo.addRoot(music);
  await repo.startScan();
  await waitForScan(f.core);
  final id = (await repo.queryTracks()).items.single.id;
  await repo.updateTags([
    id
  ], {
    'title': 'Hello',
    'artist': 'Adele',
    'album': '25',
  }, writeFile: false);
  final track = await repo.getTrack(id);
  return (id, (track.durationMs / 1000).round());
}

void main() {
  ProviderContainer container(
    CoreFixture? f, {
    required AppConfig config,
    SourceHttpClient? qq,
    SourceHttpClient? lrclib,
  }) {
    final c = ProviderContainer(overrides: [
      if (f != null) coreClientProvider.overrideWithValue(f.core),
      appConfigProvider.overrideWithValue(config),
      if (qq != null) lyricsHttpProvider('qq').overrideWithValue(qq),
      if (lrclib != null)
        lyricsHttpProvider('lrclib').overrideWithValue(lrclib),
    ]);
    addTearDown(c.dispose);
    return c;
  }

  /// lyricsProvider 是 autoDispose 的，用例里没有界面盯着它：只 `read(.future)`
  /// 的话，等结果的那一会儿它已经被放掉了（数据目录一到位它重算一遍，原来
  /// 那次加载的结果就没人接）。先挂一个监听者把它按住。
  Future<Lyrics> readLyrics(ProviderContainer c, String id) {
    final subscription = c.listen(lyricsProvider(id), (_, __) {});
    addTearDown(subscription.close);
    return c.read(lyricsProvider(id).future);
  }

  test('HTTP 没注入、核心也没起：给一个空壳，lookup 恒 null，不冒错误', () async {
    final c = container(null, config: AppConfig.forTesting());
    final service = await c.read(lyricsServiceProvider.future);
    expect(service.isEmpty, isTrue);
    expect(await service.lookup(LyricsQuery.of(fakeTrack())), isNull);
    await service.forget(LyricsQuery.of(fakeTrack()));
    // 在线开关读的是 config。
    expect(c.read(lyricsOnlineProvider), isTrue);
  });

  group('有核心', skip: coreLibraryAvailable ? null : kNoCoreLibraryReason, () {
    test('按 config 的开关和固定顺序拼出各家；改了开关要 invalidate', () async {
      final f = await CoreFixture.open();
      final config = AppConfig.forTesting();
      final qq = _ScriptedHttp((_) => _notFound);
      final lrclib = _ScriptedHttp((_) => _notFound);
      final c = container(f, config: config, qq: qq, lrclib: lrclib);

      final service = await c.read(lyricsServiceProvider.future);
      expect(service.providers.map((p) => p.id), ['qq', 'lrclib']);
      expect(service.providers.map((p) => p.name), ['QQ 音乐', 'LRCLIB']);
      expect(qq.requests, isEmpty); // 装配不发请求

      config.setLyricsProviderEnabled('qq', false);
      c.invalidate(lyricsServiceProvider);
      final rebuilt = await c.read(lyricsServiceProvider.future);
      expect(rebuilt.providers.map((p) => p.id), ['lrclib']);

      expect(c.read(lyricsOnlineProvider), isTrue);
      config.lyricsOnline = false;
      expect(c.read(lyricsOnlineProvider), isTrue); // 可变对象，不会自己重算
      c.invalidate(lyricsOnlineProvider);
      expect(c.read(lyricsOnlineProvider), isFalse);
    });

    test('本地没有 → 在线找 → 带上出处；再读一次走缓存', () async {
      final f = await CoreFixture.open();
      final (id, seconds) = await scannedTrack(f);
      final qq = _ScriptedHttp((url) => qqAnswer(url, durationSec: seconds));
      final lrclib = _ScriptedHttp((_) => _notFound);
      final c =
          container(f, config: AppConfig.forTesting(), qq: qq, lrclib: lrclib);

      final lyrics = await readLyrics(c, id);

      expect(lyrics.isOnline, isTrue);
      expect(lyrics.provider, 'qq');
      expect(lyrics.providerName, 'QQ 音乐');
      expect(lyrics.synced, isTrue);
      expect(lyrics.lines.single.text, 'Hello from QQ');
      expect(qq.requests, hasLength(2));
      expect(lrclib.requests, isEmpty); // QQ 给出了就不再问下一家

      c.invalidate(lyricsProvider(id));
      final again = await readLyrics(c, id);
      expect(again.lines.single.text, 'Hello from QQ');
      expect(qq.requests, hasLength(2)); // 缓存命中
    });

    test('本地有带时间轴的歌词：不上网', () async {
      final f = await CoreFixture.open();
      final (id, seconds) = await scannedTrack(f, withSidecar: true);
      final qq = _ScriptedHttp((url) => qqAnswer(url, durationSec: seconds));
      final c = container(f,
          config: AppConfig.forTesting(),
          qq: qq,
          lrclib: _ScriptedHttp((_) => _notFound));

      final lyrics = await readLyrics(c, id);

      expect(lyrics.source, 'sidecar');
      expect(lyrics.lines.single.text, 'local line');
      expect(qq.requests, isEmpty);
    });

    test('在线歌词关着：本地没有就是没有', () async {
      final f = await CoreFixture.open();
      final (id, seconds) = await scannedTrack(f);
      final qq = _ScriptedHttp((url) => qqAnswer(url, durationSec: seconds));
      final config = AppConfig.forTesting()..lyricsOnline = false;
      final c = container(f, config: config, qq: qq);

      final lyrics = await readLyrics(c, id);

      expect(lyrics.isEmpty, isTrue);
      expect(qq.requests, isEmpty);
    });

    test('网上也没找到：空的，不报错', () async {
      final f = await CoreFixture.open();
      final (id, seconds) = await scannedTrack(f);
      final qq = _ScriptedHttp(
          (url) => qqAnswer(url, durationSec: seconds, hit: false));
      final c = container(f,
          config: AppConfig.forTesting(),
          qq: qq,
          lrclib: _ScriptedHttp((_) => _notFound));

      final lyrics = await readLyrics(c, id);

      expect(lyrics.isEmpty, isTrue);
      expect(qq.requests, hasLength(1));
    });

    test('自动匹配挑错了：从候选里手选一条，之后走缓存，出处带着手选标记', () async {
      final f = await CoreFixture.open();
      final (id, seconds) = await scannedTrack(f);
      // 搜到两条一样像的：自动匹配取先出现的那条（错的）；按 songmid 取词，
      // 两条的词不一样。
      final qq = _ScriptedHttp((url) {
        if (!url.path.contains('client_search_cp')) {
          return SourceHttpResponse(
              status: _ok,
              body: jsonEncode({
                'code': 0,
                'lyric': url.queryParameters['songmid'] == 'RIGHT'
                    ? '[00:01.00]the right one\n'
                    : '[00:01.00]the wrong one\n',
              }));
        }
        return SourceHttpResponse(
          status: _ok,
          body: jsonEncode({
            'code': 0,
            'data': {
              'song': {
                'list': [
                  for (final mid in ['WRONG', 'RIGHT'])
                    {
                      'songmid': mid,
                      'songname': 'Hello',
                      'interval': seconds,
                      'albumname': '25',
                      'singer': [
                        {'name': 'Adele'},
                      ],
                    },
                ],
              },
            },
          }),
        );
      });
      final c = container(f,
          config: AppConfig.forTesting(),
          qq: qq,
          lrclib: _ScriptedHttp((_) => _notFound));
      final service = await c.read(lyricsServiceProvider.future);

      final auto = await readLyrics(c, id);
      expect(auto.lines.single.text, 'the wrong one');
      expect(auto.manual, isFalse);
      expect(auto.refKey, 'qq:WRONG');

      final query =
          LyricsQuery.of(await LibraryRepository(f.core).getTrack(id));
      final hits = await service.candidates(query);
      expect(hits.map((h) => h.candidate.key), ['WRONG', 'RIGHT']);
      final chosen = await service.choose(query, hits[1]);
      expect(chosen?.lines.single.text, 'the right one');

      // 播放页重读（lyricsProvider 被 invalidate 之后）：走缓存，不再发请求。
      final requestsSoFar = qq.requests.length;
      c.invalidate(lyricsProvider(id));
      final again = await readLyrics(c, id);
      expect(again.lines.single.text, 'the right one');
      expect(again.isOnline, isTrue);
      expect(again.manual, isTrue);
      expect(again.refKey, 'qq:RIGHT');
      expect(qq.requests.length, requestsSoFar);
    });

    test('在线开着但 HTTP 没注入：退回本地那一份', () async {
      final f = await CoreFixture.open();
      final (id, _) = await scannedTrack(f, withSidecar: true);
      final c = container(f, config: AppConfig.forTesting());

      final lyrics = await readLyrics(c, id);

      expect(lyrics.source, 'sidecar');
      expect(lyrics.lines.single.text, 'local line');
    });

    // §6.2「改歌词」：音匣数据目录里的覆盖层排在最前（lyrics_edits.dart）。

    test('改过的盖在最前：盖过本地 .lrc，不上网；恢复之后回到本来那份', () async {
      final f = await CoreFixture.open();
      final (id, seconds) = await scannedTrack(f, withSidecar: true);
      final qq = _ScriptedHttp((url) => qqAnswer(url, durationSec: seconds));
      final c = container(f,
          config: AppConfig.forTesting(),
          qq: qq,
          lrclib: _ScriptedHttp((_) => _notFound));

      // 覆盖层在数据目录下的 lyrics/edits。
      final store = await c.read(lyricsEditStoreProvider.future);
      expect(
        store.dir,
        '${f.dir.path}${Platform.pathSeparator}lyrics'
        '${Platform.pathSeparator}edits',
      );
      await store.write(id, '[ti:改过]\n[00:02.00]改过的那句\n');

      final lyrics = await readLyrics(c, id);

      expect(lyrics.source, 'edit');
      expect(lyrics.synced, isTrue);
      expect(lyrics.lines.single.text, '改过的那句');
      expect(qq.requests, isEmpty);

      await revertLyricsEdit(store, id);
      c.invalidate(lyricsProvider(id));
      final restored = await readLyrics(c, id);
      expect(restored.source, 'sidecar');
      expect(restored.lines.single.text, 'local line');
    });

    test('本地没有歌词的歌：改过的盖过在线歌词', () async {
      final f = await CoreFixture.open();
      final (id, seconds) = await scannedTrack(f);
      final qq = _ScriptedHttp((url) => qqAnswer(url, durationSec: seconds));
      final c = container(f,
          config: AppConfig.forTesting(),
          qq: qq,
          lrclib: _ScriptedHttp((_) => _notFound));
      final store = await c.read(lyricsEditStoreProvider.future);
      await store.write(id, '只是一句没有时间的词\n');

      final lyrics = await readLyrics(c, id);

      expect(lyrics.source, 'edit');
      expect(lyrics.synced, isFalse);
      expect(lyrics.lines.single.text, '只是一句没有时间的词');
      expect(qq.requests, isEmpty);
    });

    test('覆盖层里那份解不出歌词（只有标签）：当没有，照常本地 → 在线', () async {
      final f = await CoreFixture.open();
      final (id, _) = await scannedTrack(f, withSidecar: true);
      final c = container(f, config: AppConfig.forTesting());
      final store = await c.read(lyricsEditStoreProvider.future);
      await store.write(id, '[ti:只有标签]\n');

      final lyrics = await readLyrics(c, id);

      expect(lyrics.source, 'sidecar');
      expect(lyrics.lines.single.text, 'local line');
    });

    test('核心没起（数据目录拿不到）：覆盖层是个存不了的空实现，不报错', () async {
      final c = container(null, config: AppConfig.forTesting());
      final store = await c.read(lyricsEditStoreProvider.future);
      expect(identical(store, LyricsEditStore.disabled), isTrue);
    });
  });
}
