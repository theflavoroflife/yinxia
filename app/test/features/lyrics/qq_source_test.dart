// QQ 音乐歌词接口的两步（搜歌 → 取词）：请求长什么样、结果怎么挑、坏响应
// 怎么退。HTTP 整个换成假的，零真实流量。
import 'package:flutter_test/flutter_test.dart';
import 'package:yinxia/features/discover/data/source_http.dart';
import 'package:yinxia/features/lyrics/lyric_match.dart';
import 'package:yinxia/features/lyrics/online_lyrics.dart';
import 'package:yinxia/features/lyrics/qq_source.dart';

import 'fakes.dart';

/// 按顺序吐预设响应，同时记下每个请求。
class _FakeHttp implements SourceHttpClient {
  _FakeHttp(this.responses);

  final List<SourceHttpResponse Function()> responses;
  final requests = <(Uri, Map<String, String>?)>[];

  @override
  Future<SourceHttpResponse> get(Uri url,
      {Map<String, String>? headers}) async {
    requests.add((url, headers));
    final next = responses.removeAt(0);
    return next();
  }
}

SourceHttpResponse ok(String body) =>
    SourceHttpResponse(status: 200, body: body);
SourceHttpResponse status(int code) =>
    SourceHttpResponse(status: code, body: '');

/// 搜索结果的一条。
String song(String mid, String name, String singer, int seconds,
        {String album = '专辑'}) =>
    '{"songmid":"$mid","songname":"$name","interval":$seconds,"albumname":"$album",'
    '"singer":[{"name":"$singer"}]}';

String searchResult(List<String> songs) =>
    '{"code":0,"data":{"song":{"curnum":${songs.length},"list":[${songs.join(',')}]}}}';

final query = LyricsQuery.of(
    fakeTrack(title: '晴天', artist: '周杰伦', album: '叶惠美', durationMs: 269000));

void main() {
  late _FakeHttp http;
  late QqLyricsSource source;

  setUp(() {
    http = _FakeHttp([]);
    source = QqLyricsSource(http: http, appVersion: '1.2.3');
  });

  test('先搜歌再按 songmid 取词，两个请求都带 Referer 和 UA', () async {
    http.responses.addAll([
      () => ok(searchResult([
            song('COVER', '晴天', '某某翻唱', 269), // 同名同时长，但人不对
            song('RIGHT', '晴天', '周杰伦', 269, album: '叶惠美'),
          ])),
      () => ok('{"code":0,"lyric":"[00:29.26]故事的小黄花\\n","trans":""}'),
    ]);

    final found = await source.lookup(query);

    expect(found?.provider, 'qq');
    expect(found?.providerName, 'QQ 音乐');
    expect(found?.text, '[00:29.26]故事的小黄花'); // 首尾空白去掉了
    expect(found?.translation, '');
    expect(found?.candidateKey, 'RIGHT'); // 记着是搜索结果里的哪一条
    expect(found?.manual, isFalse);

    expect(http.requests, hasLength(2));
    final (searchUri, searchHeaders) = http.requests[0];
    expect(searchUri.host, 'c.y.qq.com');
    expect(searchUri.path, '/soso/fcgi-bin/client_search_cp');
    expect(searchUri.queryParameters['w'], '晴天 周杰伦');
    expect(searchUri.queryParameters['format'], 'json');
    expect(searchHeaders?['Referer'], 'https://y.qq.com/');
    expect(searchHeaders?['User-Agent'], 'Yinxia/1.2.3');

    final (lyricUri, lyricHeaders) = http.requests[1];
    expect(lyricUri.path, '/lyric/fcgi-bin/fcg_query_lyric_new.fcg');
    expect(lyricUri.queryParameters['songmid'], 'RIGHT');
    expect(lyricUri.queryParameters['nobase64'], '1');
    expect(lyricHeaders?['Referer'], 'https://y.qq.com/');
  });

  test('译文跟着一起回来', () async {
    http.responses.addAll([
      () => ok(searchResult([song('M', 'Hello', 'Adele', 295)])),
      () => ok(
          '{"code":0,"lyric":"[00:05.84]Hello\\n","trans":"[00:05.84]你好\\n"}'),
    ]);
    final found = await source.lookup(LyricsQuery.of(fakeTrack()));
    expect(found?.text, '[00:05.84]Hello');
    expect(found?.translation, '[00:05.84]你好');
  });

  test('搜索结果里没有像的：返回 null，不去取词', () async {
    http.responses.addAll([
      () => ok(searchResult([
            song('X', '稻香', '周杰伦', 223),
            song('Y', '晴天 (伴奏)', '周杰伦', 269),
          ])),
    ]);
    expect(await source.lookup(query), isNull);
    expect(http.requests, hasLength(1));
  });

  test('搜不到（空结果、没有 song 段）也是 null', () async {
    for (final body in [
      '{"code":0,"data":{}}',
      '{"code":0,"data":{"song":{"list":[]}}}'
    ]) {
      http.responses.add(() => ok(body));
      expect(await source.lookup(query), isNull);
    }
  });

  test('接口报错、不是 JSON、歌词为空：都当没找到', () async {
    http.responses.addAll([
      () => status(503),
      () => ok('callback_xxx(not json)'),
      () => ok('{"code":10001,"data":{}}'),
    ]);
    expect(await source.lookup(query), isNull);
    expect(await source.lookup(query), isNull);
    expect(await source.lookup(query), isNull);

    // 取词那一步失败同样不抛。
    http.responses.addAll([
      () => ok(searchResult([song('M', '晴天', '周杰伦', 269)])),
      () => ok('{"code":-1310,"lyric":""}'),
    ]);
    expect(await source.lookup(query), isNull);
  });

  test('网络错误原样抛出去（交给调度层换下一家）', () async {
    http.responses.addAll([
      () => throw const SourceHttpException('网络错误'),
    ]);
    await expectLater(
        source.lookup(query), throwsA(isA<SourceHttpException>()));
  });

  test('candidates：搜索结果每条是一条候选，key 是 songmid；没有 songmid 的不要', () async {
    http.responses.add(() => ok(searchResult([
          song('A', '晴天', '周杰伦', 269),
          '{"songname":"没有 mid","interval":100}',
          song('B', '稻香', '周杰伦', 223),
        ])));

    final hits = await source.candidates(query);

    expect(hits.map((c) => c.key), ['A', 'B']);
    expect(hits.first.provider, 'qq');
    expect(hits.first.providerName, 'QQ 音乐');
    expect(hits.first.title, '晴天');
    expect(hits.first.artists, ['周杰伦']);
    expect(hits.first.album, '专辑');
    expect(hits.first.durationMs, 269000);
    expect(hits.first.synced, isNull); // 取了词才知道带不带时间轴
    expect(hits.first.lyrics, isNull);
    expect(http.requests, hasLength(1));
  });

  test('candidates：接口报错、不是 JSON 都是空列表；网络错误照抛', () async {
    http.responses.addAll([
      () => status(503),
      () => ok('callback_xxx(not json)'),
      () => ok('{"code":10001,"data":{}}'),
    ]);
    expect(await source.candidates(query), isEmpty);
    expect(await source.candidates(query), isEmpty);
    expect(await source.candidates(query), isEmpty);

    http.responses.add(() => throw const SourceHttpException('网络错误'));
    await expectLater(
        source.candidates(query), throwsA(isA<SourceHttpException>()));
  });

  test('fetch：按候选的 songmid 取词，回来的时候记着是哪一条', () async {
    http.responses
        .add(() => ok('{"code":0,"lyric":"[00:29.26]故事的小黄花\\n","trans":""}'));

    final found = await source.fetch(const OnlineLyricsCandidate(
        title: '晴天', key: 'M', provider: 'qq', providerName: 'QQ 音乐'));

    expect(found?.provider, 'qq');
    expect(found?.text, '[00:29.26]故事的小黄花');
    expect(found?.manual, isFalse);
    expect(found?.candidateKey, 'M');
    expect(http.requests.single.$1.queryParameters['songmid'], 'M');
  });

  test('带无括号版本后缀（暗涌 MTV版）首搜无结果时自动回退用干净歌名再搜并命中', () async {
    http.responses.addAll([
      () => ok(searchResult(const [])),
      () => ok(searchResult([song('ANYONG', '暗涌', '王菲', 256)])),
      () => ok('{"code":0,"lyric":"[00:10.00]害怕悲剧重演\\n","trans":""}'),
    ]);

    final found = await source.lookup(const LyricsQuery(
      title: '暗涌 MTV版',
      artist: '王菲',
      durationMs: 278000,
    ));

    expect(found?.text, '[00:10.00]害怕悲剧重演');
    expect(http.requests, hasLength(3));
    expect(http.requests[0].$1.queryParameters['w'], '暗涌 MTV版 王菲');
    expect(http.requests[1].$1.queryParameters['w'], '暗涌 王菲');
    expect(http.requests[2].$1.queryParameters['songmid'], 'ANYONG');
  });
}
