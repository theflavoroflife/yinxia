// download.dart 的模型层。不碰核心库，纯 JSON 解析。
//
// 和 models_test.dart 一样，主要盯两件事：可空字段真的能是 null，以及字段名
// 和 handlers_download.cpp 的 toJson 对得上——名字写错了 fromJson 不会报错，
// 只会静默给出默认值，那是最难发现的一类 bug。
import 'package:flutter_test/flutter_test.dart';
import 'package:yinxia/core/models/download.dart';

/// 一条字段齐全的任务，键名照抄 handlers_download.cpp 的 toJson。
Map<String, dynamic> fullTaskJson() => {
      'id': 'd1',
      'sourceId': 'jamendo',
      'remoteId': '123',
      'title': '歌名',
      'artist': '艺术家',
      'album': '专辑',
      'url': 'https://example.invalid/a.mp3',
      'format': 'mp3',
      'quality': '320kbps',
      'bytesTotal': 4000,
      'bytesDone': 1000,
      'state': 'running',
      'errorCode': null,
      'license': 'CC BY-SA 3.0',
      'pageUrl': 'https://example.invalid/track/123',
      'coverUrl': 'https://example.invalid/cover.jpg',
      'filePath': null,
      'createdAt': 111,
      'updatedAt': 222,
    };

void main() {
  group('DownloadTask', () {
    test('reads every field the core sends', () {
      final t = DownloadTask.fromJson(fullTaskJson());
      expect(t.id, 'd1');
      expect(t.sourceId, 'jamendo');
      expect(t.remoteId, '123');
      expect(t.title, '歌名');
      expect(t.artist, '艺术家');
      expect(t.album, '专辑');
      expect(t.url, 'https://example.invalid/a.mp3');
      expect(t.format, 'mp3');
      expect(t.quality, '320kbps');
      expect(t.bytesTotal, 4000);
      expect(t.bytesDone, 1000);
      expect(t.state, DownloadState.running);
      expect(t.errorCode, isNull);
      expect(t.license, 'CC BY-SA 3.0');
      expect(t.pageUrl, 'https://example.invalid/track/123');
      expect(t.coverUrl, 'https://example.invalid/cover.jpg');
      expect(t.filePath, isNull);
      expect(t.createdAt, 111);
      expect(t.updatedAt, 222);
      expect(t.progress, 0.25);
    });

    test('an unknown total means an indeterminate progress bar', () {
      // 这是整个模型里最容易写错的一点：bytesTotal 是 null 而不是 0，所以
      // progress 必须是 null 而不是 0.0——后者会让进度条停在最左边装死。
      final json = fullTaskJson()..['bytesTotal'] = null;
      final t = DownloadTask.fromJson(json);
      expect(t.bytesTotal, isNull);
      expect(t.progress, isNull);
    });

    test('progress is clamped', () {
      // 服务器给的 Content-Length 和实际内容对不上时别让进度条溢出。
      final over = fullTaskJson()
        ..['bytesTotal'] = 100
        ..['bytesDone'] = 500;
      expect(DownloadTask.fromJson(over).progress, 1.0);
    });

    test('a missing payload degrades instead of throwing', () {
      final t = DownloadTask.fromJson(const {});
      expect(t.id, '');
      expect(t.state, DownloadState.queued);
      expect(t.progress, isNull);
    });
  });

  group('DownloadState', () {
    test('every wire name round-trips', () {
      // 这些字符串就是 repo_downloads.cpp 的 toString 写进库里的那些。
      for (final s in DownloadState.values) {
        expect(DownloadState.parse(s.wireName), s);
      }
    });

    test('an unknown state falls back to queued rather than throwing', () {
      expect(DownloadState.parse('某个以后才有的状态'), DownloadState.queued);
      expect(DownloadState.parse(null), DownloadState.queued);
    });

    test('paused counts as terminal but resumable', () {
      // 暂停了就不会自己再动——UI 可以停掉进度订阅；但它和 done 不一样，
      // 还能点"继续"。
      expect(DownloadState.paused.isTerminal, isTrue);
      expect(DownloadState.paused.canResume, isTrue);
      expect(DownloadState.running.isTerminal, isFalse);
      expect(DownloadState.queued.isTerminal, isFalse);
      // done 不能 resume：要重下得重新 enqueue。
      expect(DownloadState.done.canResume, isFalse);
      expect(DownloadState.failed.canResume, isTrue);
      expect(DownloadState.cancelled.canResume, isTrue);
    });
  });

  group('DownloadRequest', () {
    test('only sends what it was given', () {
      const r = DownloadRequest(
        sourceId: 'fake',
        remoteId: 'r',
        url: 'http://x/a',
        format: 'mp3',
      );
      expect(r.toJson(), {
        'sourceId': 'fake',
        'remoteId': 'r',
        'url': 'http://x/a',
        'format': 'mp3',
      });
    });

    test('optional metadata goes out when present', () {
      const r = DownloadRequest(
        sourceId: 'fake',
        remoteId: 'r',
        url: 'http://x/a',
        format: 'flac',
        title: '歌名',
        artist: '艺术家',
        album: '专辑',
        quality: 'lossless',
        bytesTotal: 99,
        license: 'CC0',
        pageUrl: 'http://x/page',
        coverUrl: 'http://x/cover',
      );
      final json = r.toJson();
      expect(json['title'], '歌名');
      expect(json['bytesTotal'], 99);
      expect(json['license'], 'CC0');
      expect(json['pageUrl'], 'http://x/page');
      expect(json['coverUrl'], 'http://x/cover');
    });
  });

  group('DownloadSettings', () {
    test('omitted fields are left out so the core keeps its own value', () {
      const s = DownloadSettings(concurrency: 4);
      expect(s.toJson(), {'concurrency': 4});
    });

    test('httpAvailable is read back but never sent', () {
      const s = DownloadSettings(dir: '/music', httpAvailable: false);
      expect(s.toJson().containsKey('httpAvailable'), isFalse);
      final parsed = DownloadSettings.fromJson(const {
        'dir': '/music',
        'concurrency': 3,
        'maxBytesPerSecond': 0,
        'userAgent': 'yinxia/1.0',
        'httpAvailable': false,
      });
      expect(parsed.httpAvailable, isFalse);
      expect(parsed.concurrency, 3);
    });
  });

  group('AlbumRemovalResult', () {
    test('reads the three counts removeAlbum returns', () {
      // 键名照抄 handlers_download.cpp 的 handleDownloadRemoveAlbum。
      final r = AlbumRemovalResult.fromJson(const {
        'ok': true,
        'removed': 4,
        'filesDeleted': 6,
        'bytesFreed': 1234567,
      });
      expect(r.removed, 4);
      expect(r.filesDeleted, 6);
      expect(r.bytesFreed, 1234567);
    });

    test('a degraded payload reads as zeros rather than throwing', () {
      expect(AlbumRemovalResult.fromJson(const {}).removed, 0);
      expect(AlbumRemovalResult.fromJson(const {}).filesDeleted, 0);
      expect(AlbumRemovalResult.fromJson(const {}).bytesFreed, 0);
    });
  });

  group('events', () {
    test('progress maps the -1 total onto null', () {
      // 核心在事件里用 -1 表示"不知道总共多大"（JSON 里不是 null，因为那一
      // 侧是个 int64_t）。模型要把这两种"不知道"统一掉。
      final p = DownloadProgress.fromJson(const {
        'id': 'd1',
        'bytes': 100,
        'total': -1,
        'bps': 2048,
      });
      expect(p.total, isNull);
      expect(p.fraction, isNull);
      expect(p.bps, 2048);
    });

    test('progress computes a fraction when the total is known', () {
      final p = DownloadProgress.fromJson(const {
        'id': 'd1',
        'bytes': 50,
        'total': 200,
        'bps': 0,
      });
      expect(p.fraction, 0.25);
    });

    test('done carries the state and the imported track', () {
      final d = DownloadDone.fromJson(const {
        'id': 'd1',
        'state': 'done',
        'trackId': 't9',
        'path': '/music/a.mp3',
      });
      expect(d.state, DownloadState.done);
      expect(d.trackId, 't9');
      expect(d.path, '/music/a.mp3');
      expect(d.isCancelled, isFalse);
    });

    test('an empty trackId means the file landed outside every root', () {
      // 不是错误：文件在盘上，只是下载目录还没被加成音乐库根。
      final d = DownloadDone.fromJson(const {
        'id': 'd1',
        'state': 'done',
        'trackId': '',
        'path': '/elsewhere/a.mp3',
      });
      expect(d.trackId, isEmpty);
      expect(d.path, isNotEmpty);
    });

    test('cancellation arrives as a done event', () {
      final d = DownloadDone.fromJson(const {
        'id': 'd1',
        'state': 'cancelled',
        'trackId': '',
        'path': '',
      });
      expect(d.isCancelled, isTrue);
    });

    test('error carries both the code and the human message', () {
      final e = DownloadError.fromJson(const {
        'id': 'd1',
        'code': 'not_found',
        'message': '服务器说这个地址没有东西',
      });
      expect(e.id, 'd1');
      expect(e.code, 'not_found');
      expect(e.message, '服务器说这个地址没有东西');
    });
  });
}
