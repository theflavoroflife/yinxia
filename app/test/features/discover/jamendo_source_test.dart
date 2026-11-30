// JamendoSource 对着假 HTTP 跑（§13.2 的契约）。和 download_repository_test
// 一样**一个字节的真实网络流量都不产生**：SourceHttpClient 是注入的。
//
// 这里测的是 JamendoSource 自己那一层：参数拼装（client_id/format/include/
// audioformat/UA）、字段映射（§13.2 的 results[] → SourceTrack）、缓存
// （§6.4 的两个 TTL）、错误翻译（429→quota、网络→network、坏 JSON→
// badResponse）。限速/重试是 ThrottledSourceHttpClient 的事，另有
// throttled_http_test.dart。
import 'package:flutter_test/flutter_test.dart';
import 'package:yinxia/features/discover/data/jamendo_source.dart';
import 'package:yinxia/features/discover/data/music_source.dart';
import 'package:yinxia/features/discover/data/source_http.dart';

class FakeClock {
  int ms = 1000000;
  int now() => ms;
}

/// 假源端：按序吐预设的响应/异常，并记下每一次请求的 URL 与头。
class FakeHttp implements SourceHttpClient {
  FakeHttp(this._script);

  /// 每次请求弹出一项：SourceHttpResponse 正常返回；异常对象直接抛
  /// （模拟网络层挂掉）。
  final List<Object> _script;
  final requests = <({Uri url, Map<String, String>? headers})>[];

  @override
  Future<SourceHttpResponse> get(Uri url,
      {Map<String, String>? headers}) async {
    requests.add((url: url, headers: headers));
    final next = _script.removeAt(0);
    if (next is SourceHttpResponse) return next;
    throw next;
  }
}

/// [count] 是总数（results_fullcount）；results_count 按 Jamendo 的真实
/// 语义给本页条数，翻页判据不许拿它当总数。
String jamendoBody({required String status, int? count, String results = '[]'}) =>
    '{"headers":{"status":"$status","results_count":0'
    '${count != null ? ',"results_fullcount":$count' : ''}},'
    '"results":$results}';

const oneTrack = '''
  [{
    "id": "12345",
    "name": "Sunset Drive",
    "artist_name": "Luna & The Sky",
    "album_name": "Nightfall",
    "duration": 215,
    "image": "https://img.example/12345.jpeg",
    "audio": "https://audio.example/stream/12345.mp3",
    "audiodownload": "https://audio.example/dl/12345.mp3",
    "audiodownload_allowed": true,
    "license_ccurl": "https://creativecommons.org/licenses/by-nc-nd/4.0/",
    "shareurl": "https://www.jamendo.com/track/12345"
  }]
''';

JamendoSource makeSource(
  FakeHttp http, {
  String clientId = 'test-client-id',
  FakeClock? clock,
}) =>
    JamendoSource(
      http: http,
      clientId: clientId,
      appVersion: '9.9.9',
      nowMs: (clock ?? FakeClock()).now,
    );

void main() {
  group('JamendoSource.search', () {
    test('sends the §13.2 parameter set and the User-Agent', () async {
      final http = FakeHttp(
          [SourceHttpResponse(status: 200, body: jamendoBody(status: 'success'))]);
      final source = makeSource(http);

      await source.search('chill', offset: 40, limit: 10);

      final req = http.requests.single;
      expect(req.url.host, 'api.jamendo.com');
      expect(req.url.path, '/v3.0/tracks');
      expect(req.url.queryParameters['client_id'], 'test-client-id');
      expect(req.url.queryParameters['format'], 'json');
      expect(req.url.queryParameters['search'], 'chill');
      expect(req.url.queryParameters['limit'], '10');
      expect(req.url.queryParameters['offset'], '40');
      expect(req.url.queryParameters['include'], 'musicinfo');
      expect(req.url.queryParameters['audioformat'], 'mp31');
      // 要总数（results_fullcount），翻页才有判据。
      expect(req.url.queryParameters['fullcount'], 'true');
      expect(req.headers?['User-Agent'], 'Yinxia/9.9.9');
    });

    test('results_count is the page size, not the total', () async {
      // 真实响应：一页满 1 条（limit=1），总数 87。只读 results_count 的话
      // 第一页就判「没有更多」。
      final http = FakeHttp([
        const SourceHttpResponse(
            status: 200,
            body: '{"headers":{"status":"success","results_count":1,'
                '"results_fullcount":87},"results":$oneTrack}'),
      ]);
      final page = await makeSource(http).search('x', limit: 1);
      expect(page.totalCount, 87);
      expect(page.hasMore, isTrue);
    });

    test('no fullcount: a full page still has more', () async {
      final http = FakeHttp([
        const SourceHttpResponse(
            status: 200,
            body: '{"headers":{"status":"success","results_count":1},'
                '"results":$oneTrack}'),
      ]);
      final page = await makeSource(http).search('x', limit: 1);
      expect(page.totalCount, isNull);
      expect(page.hasMore, isTrue);
    });

    test('maps the §13.2 response fields onto SourceTrack', () async {
      final http = FakeHttp([
        SourceHttpResponse(
            status: 200,
            body: jamendoBody(status: 'success', count: 87, results: oneTrack)),
      ]);
      final source = makeSource(http);

      final page = await source.search('sunset');

      expect(page.totalCount, 87);
      expect(page.offset, 0);
      expect(page.limit, 20);
      final t = page.items.single;
      expect(t.sourceId, 'jamendo');
      expect(t.remoteId, '12345');
      expect(t.title, 'Sunset Drive');
      expect(t.artist, 'Luna & The Sky');
      expect(t.album, 'Nightfall');
      expect(t.durationMs, 215000);
      expect(t.streamUrl, 'https://audio.example/stream/12345.mp3');
      expect(t.downloadUrl, 'https://audio.example/dl/12345.mp3');
      expect(t.canDownload, isTrue);
      expect(t.coverUrl, 'https://img.example/12345.jpeg');
      expect(t.license, 'https://creativecommons.org/licenses/by-nc-nd/4.0/');
      expect(t.licenseShort, 'CC BY-NC-ND 4.0');
      expect(t.pageUrl, 'https://www.jamendo.com/track/12345');
    });

    test('missing optional fields collapse to empty/null instead of throwing',
        () async {
      // 一条结果烂不该让整页搜索失败（§15.5 json.dart 的同一立场）。
      final body = jamendoBody(
          status: 'success',
          results: '[{"id":"7","name":"裸奔的歌","duration":0}]');
      final http = FakeHttp([SourceHttpResponse(status: 200, body: body)]);
      final source = makeSource(http);

      final t = (await source.search('x')).items.single;
      expect(t.title, '裸奔的歌');
      expect(t.artist, '');
      expect(t.album, '');
      expect(t.durationMs, 0);
      expect(t.streamUrl, '');
      expect(t.canDownload, isFalse);
      expect(t.coverUrl, isNull);
      expect(t.licenseShort, isNull);
    });

    test('audiodownload_allowed=false keeps the track browse-only', () async {
      final body = jamendoBody(
          status: 'success',
          results: oneTrack.replaceAll('"audiodownload_allowed": true',
              '"audiodownload_allowed": false'));
      final http = FakeHttp([SourceHttpResponse(status: 200, body: body)]);
      final source = makeSource(http);

      final t = (await source.search('x')).items.single;
      // URL 明明在响应里，但没有许可就是不给下（§13.2）。
      expect(t.downloadUrl, isNull);
      expect(t.canDownload, isFalse);
    });

    test('an empty query returns an empty page without hitting the network',
        () async {
      final http = FakeHttp([]);
      final source = makeSource(http);

      final page = await source.search('   ');
      expect(page.items, isEmpty);
      expect(http.requests, isEmpty);
    });
  });

  group('JamendoSource caching (§6.4)', () {
    test('the same keyword twice issues one request', () async {
      final http = FakeHttp([
        SourceHttpResponse(status: 200, body: jamendoBody(status: 'success')),
      ]);
      final source = makeSource(http);

      await source.search('rock');
      await source.search('rock');

      expect(http.requests, hasLength(1));
    });

    test('keyword matching is case-insensitive', () async {
      final http = FakeHttp([
        SourceHttpResponse(status: 200, body: jamendoBody(status: 'success')),
      ]);
      final source = makeSource(http);

      await source.search('Rock');
      await source.search('rock');

      expect(http.requests, hasLength(1));
    });

    test('a different page (offset) is a different request', () async {
      final http = FakeHttp([
        SourceHttpResponse(status: 200, body: jamendoBody(status: 'success')),
        SourceHttpResponse(status: 200, body: jamendoBody(status: 'success')),
      ]);
      final source = makeSource(http);

      await source.search('rock');
      await source.search('rock', offset: 20);

      expect(http.requests, hasLength(2));
      expect(http.requests[1].url.queryParameters['offset'], '20');
    });

    test('search cache survives far beyond 2 minutes (the 24h rule)',
        () async {
      final clock = FakeClock();
      final http = FakeHttp([
        SourceHttpResponse(status: 200, body: jamendoBody(status: 'success')),
      ]);
      final source = makeSource(http, clock: clock);

      await source.search('rock');
      clock.ms += const Duration(minutes: 30).inMilliseconds;
      await source.search('rock');

      // 30 分钟 < 24h：同关键词不重复请求。
      expect(http.requests, hasLength(1));
    });

    test('browse cache expires after 2 minutes', () async {
      final clock = FakeClock();
      final http = FakeHttp([
        SourceHttpResponse(status: 200, body: jamendoBody(status: 'success')),
        SourceHttpResponse(status: 200, body: jamendoBody(status: 'success')),
      ]);
      final source = makeSource(http, clock: clock);

      await source.browse();
      clock.ms += const Duration(minutes: 3).inMilliseconds;
      await source.browse();

      expect(http.requests, hasLength(2));
    });

    test('browse with a tag sends tags= and caches per tag', () async {
      final http = FakeHttp([
        SourceHttpResponse(status: 200, body: jamendoBody(status: 'success')),
        SourceHttpResponse(status: 200, body: jamendoBody(status: 'success')),
      ]);
      final source = makeSource(http);

      await source.browse(tag: 'electronic');
      await source.browse(tag: 'electronic'); // 命中缓存
      await source.browse(tag: 'jazz');

      expect(http.requests, hasLength(2));
      expect(http.requests.first.url.queryParameters['tags'], 'electronic');
      expect(http.requests.last.url.queryParameters['tags'], 'jazz');
    });
  });

  group('JamendoSource error translation', () {
    test('HTTP 429 becomes quota', () async {
      final http = FakeHttp([const SourceHttpResponse(status: 429, body: '')]);
      final source = makeSource(http);

      await expectLater(
        source.search('x'),
        throwsA(isA<SourceException>()
            .having((e) => e.code, 'code', SourceException.quota)),
      );
    });

    test('a network-level failure becomes network', () async {
      final http = FakeHttp([const SourceHttpException('连接被拒')]);
      final source = makeSource(http);

      await expectLater(
        source.search('x'),
        throwsA(isA<SourceException>()
            .having((e) => e.code, 'code', SourceException.network)),
      );
    });

    test('a non-200 status becomes network (source is down, not us)', () async {
      final http = FakeHttp([const SourceHttpResponse(status: 500, body: '')]);
      final source = makeSource(http);

      await expectLater(
        source.search('x'),
        throwsA(isA<SourceException>()
            .having((e) => e.code, 'code', SourceException.network)),
      );
    });

    test('malformed JSON becomes badResponse', () async {
      final http =
          FakeHttp([const SourceHttpResponse(status: 200, body: '<html>')]);
      final source = makeSource(http);

      await expectLater(
        source.search('x'),
        throwsA(isA<SourceException>()
            .having((e) => e.code, 'code', SourceException.badResponse)),
      );
    });

    test('headers.status error becomes badResponse', () async {
      // Jamendo 把失败放在 body 的 headers 里（比如 clientId 无效）。
      final http = FakeHttp([
        SourceHttpResponse(status: 200, body: jamendoBody(status: 'error')),
      ]);
      final source = makeSource(http);

      await expectLater(
        source.search('x'),
        throwsA(isA<SourceException>()
            .having((e) => e.code, 'code', SourceException.badResponse)),
      );
    });

    test('results that are not a list becomes badResponse', () async {
      final http = FakeHttp([
        const SourceHttpResponse(status: 200, body: '{"headers":{},"results":42}'),
      ]);
      final source = makeSource(http);

      await expectLater(
        source.search('x'),
        throwsA(isA<SourceException>()
            .having((e) => e.code, 'code', SourceException.badResponse)),
      );
    });

    test('a failed search is not cached', () async {
      final http = FakeHttp([
        const SourceHttpResponse(status: 429, body: ''),
        SourceHttpResponse(status: 200, body: jamendoBody(status: 'success')),
      ]);
      final source = makeSource(http);

      await expectLater(source.search('x'), throwsA(anything));
      await source.search('x'); // 这次成功

      expect(http.requests, hasLength(2));
    });
  });

  group('JamendoSource configuration', () {
    test('an empty clientId is unconfigured and search says so', () async {
      final http = FakeHttp([]);
      final source = makeSource(http, clientId: '');

      expect(source.configured, isFalse);
      await expectLater(
        source.search('x'),
        throwsA(isA<SourceException>()
            .having((e) => e.code, 'code', SourceException.unconfigured)),
      );
      expect(http.requests, isEmpty);
    });
  });

  group('JamendoSource.resolveStream / resolveDownload', () {
    SourceTrack trackOf({String? downloadUrl}) => SourceTrack(
          sourceId: 'jamendo',
          remoteId: '12345',
          title: 't',
          artist: 'a',
          album: 'al',
          durationMs: 1,
          streamUrl: 'https://audio.example/stream/12345.mp3',
          downloadUrl: downloadUrl,
        );

    test('resolveStream returns the stream url as a Uri', () async {
      final source = makeSource(FakeHttp([]));
      final uri = await source.resolveStream(trackOf());
      expect(uri.toString(), 'https://audio.example/stream/12345.mp3');
    });

    test('resolveDownload returns an mp3 spec', () async {
      final source = makeSource(FakeHttp([]));
      final spec = await source.resolveDownload(
          trackOf(downloadUrl: 'https://audio.example/dl/12345.mp3'),
          QualityTier.losslessFirst);
      expect(spec.url, 'https://audio.example/dl/12345.mp3');
      expect(spec.format, 'mp3');
    });

    test('resolveDownload on a browse-only track says notDownloadable',
        () async {
      final source = makeSource(FakeHttp([]));
      await expectLater(
        source.resolveDownload(trackOf(), QualityTier.compact),
        throwsA(isA<SourceException>()
            .having((e) => e.code, 'code', SourceException.notDownloadable)),
      );
    });
  });
}
