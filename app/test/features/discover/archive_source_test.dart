// InternetArchiveSource 对着假 HTTP 跑，和 jamendo_source_test 同一套路：
// 一个字节的真实网络流量都不产生。响应体是 2026-11-30 对真接口抓下来再
// 删减的（字段形态——creator 数组、length 两种写法——都保留了）。
import 'package:flutter_test/flutter_test.dart';
import 'package:yinxia/features/discover/data/archive_source.dart';
import 'package:yinxia/features/discover/data/music_source.dart';
import 'package:yinxia/features/discover/data/source_http.dart';

import 'jamendo_source_test.dart' show FakeClock, FakeHttp;

SourceHttpResponse ok(String body) => SourceHttpResponse(status: 200, body: body);

const searchBody = '''
{"responseHeader":{"status":0},
 "response":{"numFound":95124,"start":0,"docs":[
  {"creator":"EAR OF THE RAT","identifier":"EotrGoBeyond",
   "licenseurl":"http://creativecommons.org/licenses/by/2.5/ca/","title":"EOTR go beyond"},
  {"creator":["Alice","Bob"],"identifier":"duo-live",
   "licenseurl":"https://creativecommons.org/publicdomain/zero/1.0/","title":"Duo Live"},
  {"identifier":"","title":"broken row"}
 ]}}
''';

/// 一个 item：两首原件（一首 FLAC 带 VBR MP3 / Ogg 衍生，一首 MP3 带 64k
/// 衍生）+ 封面图、频谱图这些非音频文件。音轨号故意倒着放。
const itemBody = '''
{"metadata":{"identifier":"EotrGoBeyond","title":"GO BEYOND","creator":"EAR OF THE RAT",
  "licenseurl":"http://creativecommons.org/licenses/by/2.5/ca/"},
 "files":[
  {"name":"099gobeyond.jpg","source":"original","format":"JPEG"},
  {"name":"2ride.mp3","source":"original","title":"ride from a stranger","format":"VBR MP3",
   "track":"2","length":"157.04","album":"GO BEYOND . . ."},
  {"name":"2ride_64kb.mp3","source":"derivative","format":"64Kbps MP3","original":"2ride.mp3",
   "length":"02:37"},
  {"name":"disc 1/1 rain #1.flac","source":"original","title":"a rain song","format":"Flac",
   "track":"01/12","artist":"EOTR"},
  {"name":"disc 1/1 rain #1.mp3","source":"derivative","format":"VBR MP3",
   "original":"disc 1/1 rain #1.flac","length":"92.02"},
  {"name":"disc 1/1 rain #1.ogg","source":"derivative","format":"Ogg Vorbis",
   "original":"disc 1/1 rain #1.flac","length":"91.99"},
  {"name":"2ride.png","source":"derivative","format":"PNG","original":"2ride.mp3"}
 ]}
''';

InternetArchiveSource makeSource(FakeHttp http, {FakeClock? clock}) =>
    InternetArchiveSource(
      http: http,
      appVersion: '9.9.9',
      nowMs: (clock ?? FakeClock()).now,
    );

void main() {
  group('search', () {
    test('queries CC-licensed audio only, page from offset, with UA', () async {
      final http = FakeHttp([ok(searchBody)]);
      await makeSource(http).search('rock "n" roll', offset: 40, limit: 20);

      final url = http.requests.single.url;
      expect(url.host, 'archive.org');
      expect(url.path, '/advancedsearch.php');
      final q = url.queryParameters['q']!;
      expect(q, contains('(rock  n  roll)'));
      expect(q, contains('mediatype:(audio)'));
      expect(q, contains('licenseurl:*creativecommons.org*'));
      expect(url.queryParameters['page'], '3');
      expect(url.queryParameters['rows'], '20');
      expect(url.queryParametersAll['fl[]'],
          containsAll(['identifier', 'title', 'creator', 'licenseurl']));
      expect(url.queryParameters.containsKey('sort[]'), isFalse);
      expect(http.requests.single.headers?['User-Agent'], 'Yinxia/9.9.9');
    });

    test('docs become collection rows; empty identifiers are dropped', () async {
      final page = await makeSource(FakeHttp([ok(searchBody)])).search('x');

      expect(page.totalCount, 95124);
      expect(page.items, hasLength(2));
      final first = page.items.first;
      expect(first.sourceId, 'archive');
      expect(first.remoteId, 'EotrGoBeyond');
      expect(first.isCollection, isTrue);
      expect(first.canDownload, isFalse);
      expect(first.licenseShort, 'CC BY 2.5');
      expect(first.pageUrl, 'https://archive.org/details/EotrGoBeyond');
      expect(first.coverUrl, 'https://archive.org/services/img/EotrGoBeyond');
      expect(page.items[1].artist, 'Alice / Bob');
    });

    test('empty keyword makes no request', () async {
      final http = FakeHttp([]);
      final page = await makeSource(http).search('   ');
      expect(page.items, isEmpty);
      expect(http.requests, isEmpty);
    });

    test('same keyword is cached (case-insensitive) until the TTL', () async {
      final clock = FakeClock();
      final http = FakeHttp([ok(searchBody), ok(searchBody)]);
      final source = makeSource(http, clock: clock);
      await source.search('Rock');
      await source.search('rock');
      expect(http.requests, hasLength(1));
      clock.ms += const Duration(hours: 25).inMilliseconds;
      await source.search('rock');
      expect(http.requests, hasLength(2));
    });

    test('errors: 429 → quota, 5xx → network, junk → badResponse', () async {
      Future<String> codeOf(Object reply) async {
        try {
          await makeSource(FakeHttp([reply])).search('x');
        } on SourceException catch (e) {
          return e.code;
        }
        return 'none';
      }

      expect(await codeOf(const SourceHttpResponse(status: 429, body: '')),
          SourceException.quota);
      expect(await codeOf(const SourceHttpResponse(status: 503, body: '')),
          SourceException.network);
      expect(await codeOf(const SourceHttpException('down')),
          SourceException.network);
      expect(await codeOf(ok('<html>')), SourceException.badResponse);
      expect(await codeOf(ok('{"response":{}}')), SourceException.badResponse);
    });
  });

  group('browse', () {
    test('sorts by downloads; tag maps to subject, hiphop to both spellings',
        () async {
      final http = FakeHttp([ok(searchBody), ok(searchBody), ok(searchBody)]);
      final source = makeSource(http);
      await source.browse();
      await source.browse(tag: 'jazz');
      await source.browse(tag: 'hiphop');

      expect(http.requests[0].url.queryParameters['sort[]'], 'downloads desc');
      expect(http.requests[0].url.queryParameters['q'],
          isNot(contains('subject')));
      expect(http.requests[1].url.queryParameters['q'],
          contains('subject:(jazz)'));
      expect(http.requests[2].url.queryParameters['q'],
          contains('subject:(hiphop OR "hip hop")'));
    });
  });

  group('tracksOf', () {
    late List<SourceTrack> tracks;
    late FakeHttp http;

    setUp(() async {
      http = FakeHttp([ok(searchBody), ok(itemBody)]);
      final source = makeSource(http);
      final item = (await source.search('x')).items.first;
      tracks = await source.tracksOf(item);
    });

    test('hits /metadata/<identifier>', () {
      expect(http.requests[1].url.toString(),
          'https://archive.org/metadata/EotrGoBeyond');
    });

    test('one track per original audio file, ordered by track number', () {
      expect(tracks.map((t) => t.title), ['a rain song', 'ride from a stranger']);
      expect(tracks.every((t) => !t.isCollection), isTrue);
    });

    test('fields fall back file → item metadata', () {
      final rain = tracks[0];
      final ride = tracks[1];
      expect(rain.remoteId, 'EotrGoBeyond/disc 1/1 rain #1.flac');
      expect(rain.artist, 'EOTR');
      expect(ride.artist, 'EAR OF THE RAT');
      expect(rain.album, 'GO BEYOND');
      expect(ride.album, 'GO BEYOND . . .');
      expect(rain.durationMs, 92020);
      expect(ride.durationMs, 157040);
      expect(rain.licenseShort, 'CC BY 2.5');
    });

    test('download options rank FLAC first, then lossy by bitrate', () {
      expect(tracks[0].downloadOptions.map((o) => o.format),
          ['flac', 'mp3', 'ogg']);
      expect(tracks[1].downloadOptions.map((o) => o.quality),
          ['VBR MP3', '64Kbps MP3']);
    });

    test('URLs encode each path segment but keep subdirectories', () {
      expect(tracks[0].downloadUrl,
          'https://archive.org/download/EotrGoBeyond/disc%201/1%20rain%20%231.flac');
      // 试听走最好的有损档，不拿无损去吃流量。
      expect(tracks[0].streamUrl, endsWith('.mp3'));
    });

    test('resolveDownload honours the quality tier', () async {
      final source = makeSource(FakeHttp([]));
      final lossless =
          await source.resolveDownload(tracks[0], QualityTier.losslessFirst);
      final compact =
          await source.resolveDownload(tracks[0], QualityTier.compact);
      expect(lossless.format, 'flac');
      expect(compact.format, 'mp3');
      expect(compact.quality, 'VBR MP3');
    });

    test('a single track (non-collection) is returned as-is', () async {
      final again = await makeSource(FakeHttp([])).tracksOf(tracks[0]);
      expect(again, [tracks[0]]);
    });

    test('an unknown identifier ({} body) is badResponse', () async {
      final source = makeSource(FakeHttp([ok(searchBody), ok('{}')]));
      final item = (await source.search('x')).items.first;
      expect(
          () => source.tracksOf(item),
          throwsA(isA<SourceException>()
              .having((e) => e.code, 'code', SourceException.badResponse)));
    });

    test('item file lists are cached', () async {
      final h = FakeHttp([ok(searchBody), ok(itemBody)]);
      final source = makeSource(h);
      final item = (await source.search('x')).items.first;
      await source.tracksOf(item);
      await source.tracksOf(item);
      expect(h.requests, hasLength(2));
    });
  });

  group('pickDownloadOption', () {
    const flac = DownloadSpec(url: 'f', format: 'flac');
    const wav = DownloadSpec(url: 'w', format: 'wav');
    const mp3 = DownloadSpec(url: 'm', format: 'mp3');

    test('losslessFirst skips WAV in favour of lossy', () {
      expect(pickDownloadOption([wav, mp3], QualityTier.losslessFirst), mp3);
      expect(pickDownloadOption([flac, mp3], QualityTier.losslessFirst), flac);
    });

    test('compact takes the first lossy, or falls back to the first', () {
      expect(pickDownloadOption([flac, mp3], QualityTier.compact), mp3);
      expect(pickDownloadOption([flac], QualityTier.compact), flac);
    });

    test('nothing to pick → null', () {
      expect(pickDownloadOption(const [], QualityTier.auto), isNull);
    });
  });
}
