// 模型的 fromJson。同样不碰核心库。
//
// 这组用例主要盯两件事：可空字段真的能是 null，以及字段名和核心的
// handlers_*.cpp 对得上（名字写错了 fromJson 不会报错，只会静默给出默认值，
// 那是最难发现的一类 bug）。
import 'package:flutter_test/flutter_test.dart';
import 'package:yinxia/core/models/library.dart';
import 'package:yinxia/core/models/playlist.dart';
import 'package:yinxia/core/models/track.dart';

/// 一首字段齐全的曲目，键名照抄 handlers_library.cpp 的 trackToJson。
Map<String, dynamic> fullTrackJson() => {
      'id': 't1',
      'rootId': 'r1',
      'path': 'Ann/One/01.flac',
      'contentId': 'c1',
      'title': 'Alpha',
      'artist': 'Ann',
      'album': 'One',
      'albumArtist': 'Ann',
      'trackNo': 1,
      'discNo': 2,
      'year': 2001,
      'genre': 'Rock',
      'durationMs': 180000,
      'bitrate': 320,
      'sampleRate': 44100,
      'channels': 2,
      'format': 'flac',
      'size': 1024,
      'mtime': 1700000000000,
      'coverId': 'abc',
      'sourceId': null,
      'remoteId': null,
      'addedAt': 1700000000001,
      'rev': 3,
      'updatedAt': 1700000000002,
      'deletedAt': null,
    };

void main() {
  group('Track', () {
    test('reads every field', () {
      final t = Track.fromJson(fullTrackJson());
      expect(t.id, 't1');
      expect(t.path, 'Ann/One/01.flac');
      expect(t.contentId, 'c1');
      expect(t.trackNo, 1);
      expect(t.discNo, 2);
      expect(t.year, 2001);
      expect(t.genre, 'Rock');
      expect(t.durationMs, 180000);
      expect(t.bitrate, 320);
      expect(t.sampleRate, 44100);
      expect(t.channels, 2);
      expect(t.format, 'flac');
      expect(t.size, 1024);
      expect(t.mtime, 1700000000000);
      expect(t.coverId, 'abc');
      expect(t.sourceId, isNull);
      expect(t.rev, 3);
      expect(t.deletedAt, isNull);
    });

    test('keeps optional fields null instead of defaulting them', () {
      // 核心按 null 下发可选字段。把 trackNo 当成 0 会让"第 0 轨"冒出来。
      final json = fullTrackJson()
        ..['trackNo'] = null
        ..['year'] = null
        ..['bitrate'] = null
        ..['coverId'] = null;
      final t = Track.fromJson(json);
      expect(t.trackNo, isNull);
      expect(t.year, isNull);
      expect(t.bitrate, isNull);
      expect(t.coverId, isNull);
    });

    test('survives a completely empty object', () {
      // 一个字段的形状对不上不该让整页曲目加载失败。
      final t = Track.fromJson(const {});
      expect(t.id, '');
      expect(t.durationMs, 0);
      expect(t.trackNo, isNull);
    });

    test('falls back to the album artist for display', () {
      final json = fullTrackJson()..['artist'] = '';
      expect(Track.fromJson(json).displayArtist, 'Ann');
    });
  });

  group('Page', () {
    test('keeps total separate from the page length', () {
      final page = Page.fromJson({
        'total': 500,
        'items': [fullTrackJson(), fullTrackJson()],
      }, Track.fromJson);
      expect(page.total, 500);
      expect(page.length, 2);
    });

    test('treats a missing items array as empty', () {
      final page = Page.fromJson(const {'total': 0}, Track.fromJson);
      expect(page.isEmpty, isTrue);
    });
  });

  group('library models', () {
    test('LibraryRoot reads trackCount from the "count" key', () {
      // §4.2 的字段名是 count，Dart 这边叫 trackCount——最容易错的一处。
      final r = LibraryRoot.fromJson(const {
        'id': 'r1',
        'path': 'G:/music',
        'enabled': true,
        'addedAt': 1,
        'count': 42,
      });
      expect(r.trackCount, 42);
      expect(r.enabled, isTrue);
    });

    test('Album keeps a missing year and cover null', () {
      final a = Album.fromJson(const {
        'album': 'One',
        'albumArtist': 'Ann',
        'trackCount': 10,
        'durationMs': 100,
        'year': null,
        'coverId': null,
      });
      expect(a.year, isNull);
      expect(a.coverId, isNull);
      expect(a.trackCount, 10);
    });

    test('Artist reads its aggregate counts', () {
      final a = Artist.fromJson(const {
        'artist': 'Ann',
        'trackCount': 10,
        'albumCount': 2,
        'durationMs': 100,
      });
      expect(a.albumCount, 2);
    });

    test('FolderNode nests and sums recursively', () {
      final tree = FolderNode.fromJson(const {
        'name': '',
        'path': '',
        'trackCount': 1,
        'children': [
          {
            'name': 'Ann',
            'path': 'Ann',
            'trackCount': 2,
            'children': [
              {'name': 'One', 'path': 'Ann/One', 'trackCount': 3, 'children': []},
            ],
          },
        ],
      });
      // trackCount 只算本层，totalTrackCount 才含子目录。
      expect(tree.trackCount, 1);
      expect(tree.totalTrackCount, 6);
      expect(tree.children.single.children.single.path, 'Ann/One');
    });

    test('ScanStatus has no progress until total is known', () {
      // 遍历阶段 total 还是 0，这时候算百分比会显示一个跳动的假进度。
      final counting = ScanStatus.fromJson(const {'running': true, 'total': 0});
      expect(counting.progress, isNull);

      final running = ScanStatus.fromJson(
        const {'running': true, 'total': 4, 'scanned': 1},
      );
      expect(running.progress, 0.25);
    });
  });

  group('playlist models', () {
    test('PlaylistItem distinguishes its own id from the track id', () {
      final item = PlaylistItem.fromJson(const {
        'id': 'i1',
        'playlistId': 'p1',
        'trackId': 't1',
        'trackRef': null,
        'sortKey': 'a0',
        'addedAt': 1,
        'rev': 1,
        'updatedAt': 1,
        'deviceId': 'd1',
        'deletedAt': null,
      });
      expect(item.id, 'i1');
      expect(item.trackId, 't1');
      expect(item.trackRef, isNull);
    });

    test('PlayState tells "never played" from "played back to zero"', () {
      expect(PlayState.fromJson(const {'positionMs': 0, 'updatedAt': null}).hasRecord,
          isFalse);
      expect(PlayState.fromJson(const {'positionMs': 0, 'updatedAt': 5}).hasRecord,
          isTrue);
    });

    test('HistoryEntry reads its position and its numeric id', () {
      final h = HistoryEntry.fromJson(const {
        'id': 7,
        'trackId': 't1',
        'trackRef': null,
        'playedAt': 10,
        'positionMs': 1234,
        'deviceId': 'd1',
      });
      expect(h.positionMs, 1234);
      // play_history 的主键是自增 rowid，不是 UUID——这里曾经按 String 读，
      // 结果 asString 悄悄兜底成了空串。
      expect(h.id, 7);
    });
  });
}
