// §6.4 的纯逻辑部分：许可简称的推导（ccLicenseShortName）和几个枚举的
// 线上值。许可必须展示（FR-2.2），所以这个函数的兜底行为（认不出来就
// 原样返回 URL）也钉了一条用例。
import 'package:flutter_test/flutter_test.dart';
import 'package:yinxia/features/discover/data/music_source.dart';

void main() {
  group('ccLicenseShortName', () {
    test('by-nc-nd with version', () {
      expect(
        ccLicenseShortName(
            'http://creativecommons.org/licenses/by-nc-nd/3.0/'),
        'CC BY-NC-ND 3.0',
      );
    });

    test('plain by without trailing slash', () {
      expect(
        ccLicenseShortName('https://creativecommons.org/licenses/by/4.0'),
        'CC BY 4.0',
      );
    });

    test('by-sa with a host prefix in the path', () {
      // Jamendo 给的 ccurl 里 host 是 creativecommons.org，但也有曲源给
      // creativecommons.org 的镜像路径——只要 segments 里有 licenses 就认。
      expect(
        ccLicenseShortName('https://mirrors.example.org/cc/licenses/by-sa/2.5/'),
        'CC BY-SA 2.5',
      );
    });

    test('publicdomain zero', () {
      expect(
        ccLicenseShortName(
            'http://creativecommons.org/publicdomain/zero/1.0/'),
        'CC0 1.0',
      );
    });

    test('publicdomain mark', () {
      expect(
        ccLicenseShortName(
            'https://creativecommons.org/publicdomain/mark/1.0/'),
        'CC PDM 1.0',
      );
    });

    test('unrecognized input is returned verbatim, not blank', () {
      // 许可必须展示：宁可给一长串 URL 也不给空白，更不能抛。
      expect(ccLicenseShortName('https://example.org/some-license'),
          'https://example.org/some-license');
    });

    test('extra trailing slashes are tolerated', () {
      expect(
        ccLicenseShortName('https://creativecommons.org/licenses/by//'),
        'CC BY',
      );
    });
  });

  group('QualityTier', () {
    test('wire names match config.json (§8.2)', () {
      expect(QualityTier.losslessFirst.wireName, 'losslessFirst');
      expect(QualityTier.compact.wireName, 'compact');
      expect(QualityTier.auto.wireName, 'auto');
    });

    test('parse falls back to losslessFirst', () {
      expect(QualityTier.parse('losslessFirst'), QualityTier.losslessFirst);
      expect(QualityTier.parse(null), QualityTier.losslessFirst);
      expect(QualityTier.parse('不认识的值'), QualityTier.losslessFirst);
    });
  });

  group('SourceTrack', () {
    test('canDownload requires both the url and the permission', () {
      const allowed = SourceTrack(
        sourceId: 'jamendo',
        remoteId: '1',
        title: 't',
        artist: 'a',
        album: 'al',
        durationMs: 0,
        streamUrl: 'http://x/y.mp3',
        downloadUrl: 'http://x/d.mp3',
      );
      const forbidden = SourceTrack(
        sourceId: 'jamendo',
        remoteId: '1',
        title: 't',
        artist: 'a',
        album: 'al',
        durationMs: 0,
        streamUrl: 'http://x/y.mp3',
        downloadUrl: null,
      );
      expect(allowed.canDownload, isTrue);
      expect(forbidden.canDownload, isFalse);
    });

    test('licenseShort delegates to ccLicenseShortName', () {
      const track = SourceTrack(
        sourceId: 'jamendo',
        remoteId: '1',
        title: 't',
        artist: 'a',
        album: 'al',
        durationMs: 0,
        streamUrl: 's',
        license: 'https://creativecommons.org/licenses/by-nc/4.0/',
      );
      expect(track.licenseShort, 'CC BY-NC 4.0');
    });
  });

  group('SearchPage', () {
    SourceTrack filler(int i) => SourceTrack(
          sourceId: 'jamendo',
          remoteId: '$i',
          title: 't$i',
          artist: 'a',
          album: 'al',
          durationMs: 0,
          streamUrl: 's',
        );

    test('hasMore is true while pages are still filling up', () {
      final page = SearchPage(
        items: [for (var i = 0; i < 20; i++) filler(i)],
        offset: 0,
        limit: 20,
        totalCount: 41,
      );
      expect(page.hasMore, isTrue);
    });

    test('hasMore is false on the last partial page', () {
      final page = SearchPage(
        items: [filler(40)],
        offset: 40,
        limit: 20,
        totalCount: 41,
      );
      expect(page.hasMore, isFalse);
    });

    test('an empty page is always the end, even if the count disagrees', () {
      // totalCount 是请求前算的，可能过期；空页是服务器刚说过的话。
      const page = SearchPage(items: [], offset: 40, limit: 20, totalCount: 41);
      expect(page.hasMore, isFalse);
    });

    test('hasMore is optimistic when the source did not report a total', () {
      final page = SearchPage(
          items: [for (var i = 0; i < 20; i++) filler(i)], offset: 0, limit: 20);
      expect(page.hasMore, isTrue);
      const empty = SearchPage(items: [], offset: 20, limit: 20);
      expect(empty.hasMore, isFalse);
    });

    test('without a total, a short page is the last one', () {
      final page = SearchPage(
          items: [for (var i = 0; i < 7; i++) filler(i)], offset: 20, limit: 20);
      expect(page.hasMore, isFalse);
    });
  });
}
