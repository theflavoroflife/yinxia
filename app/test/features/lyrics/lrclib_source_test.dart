// LRCLIB 歌词接口：先 /api/get 精确、后 /api/search 模糊，带时间轴的优先。
// HTTP 整个换成假的，零真实流量。
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:yinxia/features/discover/data/source_http.dart';
import 'package:yinxia/features/lyrics/lyric_match.dart';
import 'package:yinxia/features/lyrics/lrclib_source.dart';

import 'fakes.dart';

class _FakeHttp implements SourceHttpClient {
  _FakeHttp(this.responses);

  final List<SourceHttpResponse Function()> responses;
  final requests = <(Uri, Map<String, String>?)>[];

  @override
  Future<SourceHttpResponse> get(Uri url,
      {Map<String, String>? headers}) async {
    requests.add((url, headers));
    return responses.removeAt(0)();
  }
}

SourceHttpResponse ok(String body) =>
    SourceHttpResponse(status: 200, body: body);
SourceHttpResponse notFound() =>
    const SourceHttpResponse(status: 404, body: '');

/// LRCLIB 的一条结果。`synced` / `plain` / `translated` 给 null 就不带这个键。
String item({
  Object id = 1,
  String name = 'Hello',
  String artist = 'Adele',
  String album = '25',
  num duration = 295.5,
  String? synced = "[00:05.84]Hello, it's me\n",
  String? plain,
  String? translated,
  bool instrumental = false,
}) =>
    jsonEncode({
      'id': id,
      'name': name,
      'trackName': name,
      'artistName': artist,
      'albumName': album,
      'duration': duration,
      'instrumental': instrumental,
      'hasWordSync': false,
      if (plain != null) 'plainLyrics': plain,
      if (synced != null) 'syncedLyrics': synced,
      if (translated != null) 'translatedLyrics': translated,
    });

/// 搜索结果：一个 JSON 数组。
String results(List<String> items) => '[${items.join(',')}]';

final query = LyricsQuery.of(fakeTrack());

void main() {
  late _FakeHttp http;
  late LrclibSource source;

  setUp(() {
    http = _FakeHttp([]);
    source = LrclibSource(http: http, appVersion: '1.2.3');
  });

  String path(int i) => http.requests[i].$1.path;

  test('精确命中：带专辑问 /api/get 一次就回', () async {
    http.responses.add(() => ok(item(translated: "[00:05.84]你好\n")));

    final found = await source.lookup(query);

    expect(found?.provider, 'lrclib');
    expect(found?.providerName, 'LRCLIB');
    expect(found?.text, "[00:05.84]Hello, it's me"); // 首尾空白去掉了
    expect(found?.translation, "[00:05.84]你好");

    expect(http.requests, hasLength(1));
    final (uri, headers) = http.requests.single;
    expect(uri.host, 'lrclib.net');
    expect(uri.path, '/api/get');
    expect(uri.queryParameters, {
      'artist_name': 'Adele',
      'track_name': 'Hello',
      'duration': '295',
      'album_name': '25',
    });
    expect(headers?['User-Agent'], 'Yinxia/1.2.3');
  });

  test('带专辑 404：去掉专辑再问一次', () async {
    http.responses.addAll([
      notFound,
      () => ok(item(album: '25 (Deluxe)')),
    ]);
    final found = await source.lookup(query);
    expect(found, isNotNull);
    expect(http.requests, hasLength(2));
    expect(
        http.requests[1].$1.queryParameters.containsKey('album_name'), isFalse);
    expect(http.requests[1].$1.queryParameters['track_name'], 'Hello');
  });

  test('精确都没有：走搜索，带时间轴的排在纯文本前面', () async {
    http.responses.addAll([
      notFound,
      notFound,
      () => ok(results([
            item(
                duration: 295.0,
                synced: null,
                plain: 'plain only\n'), // 时长最准但没时间轴
            item(duration: 296.0, synced: "[00:06.07]Hello, it's me\n"),
            item(artist: 'Someone Else', synced: '[00:01.00]cover\n'), // 同名不同人
          ])),
    ]);
    final found = await source.lookup(query);
    expect(path(2), '/api/search');
    expect(http.requests[2].$1.queryParameters,
        {'artist_name': 'Adele', 'track_name': 'Hello'});
    expect(found?.text, "[00:06.07]Hello, it's me");
  });

  test('只有纯文本的也收（垫底用）', () async {
    http.responses.addAll([
      notFound,
      notFound,
      () => ok(results([
            item(duration: 295.0, synced: null, plain: 'just words\n'),
          ])),
    ]);
    final found = await source.lookup(query);
    expect(found?.text, 'just words');
  });

  test('全都没有返回 null', () async {
    http.responses.addAll([notFound, notFound, () => ok('[]')]);
    expect(await source.lookup(query), isNull);
    expect(http.requests, hasLength(3));
  });

  test('本地没有时长：跳过精确匹配直接搜', () async {
    http.responses.add(() => ok(results([item()])));
    final found =
        await source.lookup(const LyricsQuery(title: 'Hello', artist: 'Adele'));
    expect(found, isNotNull);
    expect(http.requests, hasLength(1));
    expect(path(0), '/api/search');
  });

  test('精确接口回了个同名不同人的：过一遍打分，不认', () async {
    http.responses.addAll([
      () => ok(item(artist: 'Tribute Band', synced: '[00:01.00]x\n')),
      notFound, // 不带专辑再问一次
      () => ok('[]'), // 最后走搜索
    ]);
    expect(await source.lookup(query), isNull);
    expect(http.requests, hasLength(3));
  });

  test('搜索回的不是 JSON / 5xx：当没找到；网络错误原样抛', () async {
    // 每次问都是「带专辑 → 不带专辑 → 搜索」三步。
    http.responses.addAll([
      notFound,
      notFound,
      () => const SourceHttpResponse(status: 503, body: ''),
      notFound,
      notFound,
      () => ok('not json'),
    ]);
    expect(await source.lookup(query), isNull);
    expect(await source.lookup(query), isNull);

    http.responses.add(() => throw const SourceHttpException('网络错误'));
    await expectLater(
        source.lookup(query), throwsA(isA<SourceHttpException>()));
  });

  test('candidates：搜索结果每条是一条候选，自带歌词和 id；没有歌词的不要', () async {
    http.responses.add(() => ok(results([
          item(id: 11),
          item(
              id: 12,
              name: 'Hello (Piano Version)',
              artist: 'Someone',
              synced: null,
              plain: 'words\n'),
          item(id: 13, synced: null, plain: null),
        ])));

    final hits = await source.candidates(query);

    expect(hits.map((c) => c.key), ['11', '12']);
    expect(hits.first.provider, 'lrclib');
    expect(hits.first.providerName, 'LRCLIB');
    expect(hits.first.title, 'Hello');
    expect(hits.first.artists, ['Adele']);
    expect(hits.first.durationMs, 295500);
    expect(hits.first.synced, isTrue);
    expect(hits.first.lyrics?.text, "[00:05.84]Hello, it's me");
    expect(hits.first.lyrics?.candidateKey, '11');
    // 搜的时候就看得出没有时间轴。
    expect(hits[1].synced, isFalse);
    expect(hits[1].lyrics?.text, 'words');
    // 只搜这一次，不先走精确匹配。
    expect(http.requests, hasLength(1));
    expect(path(0), '/api/search');
  });

  test('fetch：搜索时已经带了歌词，不再请求', () async {
    http.responses.add(() => ok(results([item(id: 21)])));
    final hits = await source.candidates(query);

    final found = await source.fetch(hits.single);

    expect(found?.candidateKey, '21');
    expect(found?.manual, isFalse);
    expect(found?.text, "[00:05.84]Hello, it's me");
    expect(http.requests, hasLength(1));
  });

  test('精确匹配拿到的也记着条目 id', () async {
    http.responses.add(() => ok(item(id: 31)));
    expect((await source.lookup(query))?.candidateKey, '31');
  });

  test('candidates：回的不是 JSON / 5xx 都是空列表', () async {
    http.responses.addAll([
      () => ok('not json'),
      () => const SourceHttpResponse(status: 503, body: ''),
    ]);
    expect(await source.candidates(query), isEmpty);
    expect(await source.candidates(query), isEmpty);
  });

  test('港台歌跨语言歌手回退：中文「笑忘书 / 王菲」搜不到时回退仅歌名，命中「笑忘书 / Faye Wong」且排除张敬轩', () async {
    const fayeQuery = LyricsQuery(
      title: '笑忘书',
      artist: '王菲',
      album: '寓言',
      durationMs: 269933,
    );
    http.responses.addAll([
      notFound, // /api/get 带专辑
      notFound, // /api/get 不带专辑
      () => ok(results([])), // /api/search?track_name=笑忘书&artist_name=王菲 → 空
      () => ok(results([
            item(
              id: 801,
              name: '笑忘书',
              artist: '张敬轩',
              album: '笑忘书',
              duration: 273.3,
              synced: '[00:01.00]张敬轩版本',
            ),
            item(
              id: 802,
              name: '笑忘书',
              artist: 'Faye Wong',
              album: 'Fable',
              duration: 269.88,
              synced: '[00:12.36]没有蜡烛就不用勉强庆祝',
            ),
          ])), // /api/search?track_name=笑忘书 → 返回张敬轩 + Faye Wong
    ]);

    final found = await source.lookup(fayeQuery);
    expect(found, isNotNull);
    expect(found!.candidateKey, '802');
    expect(found.text, contains('没有蜡烛就不用勉强庆祝'));
  });
}
