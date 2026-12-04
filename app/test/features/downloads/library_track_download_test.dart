// §7.1：验证唱盘页下载落盘与离线缓存互相独立，存下来的文件记进账本。
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:yinxia/core/models/library.dart';
import 'package:yinxia/core/models/track.dart';
import 'package:yinxia/features/downloads/library_track_download.dart';
import 'package:yinxia/features/downloads/saved_downloads.dart';
import 'package:yinxia/features/sources/storage_provider.dart';

class _Remote extends Fake implements StorageProvider {
  bool authorized = false;
  int reads = 0;

  @override
  Future<void> ensureAuthorized() async => authorized = true;

  @override
  Future<RemoteBody> openRead(RemoteEntry file,
      {int? start, int? endInclusive}) async {
    expect(authorized, isTrue);
    reads++;
    return RemoteBody(Stream.value([1, 2, 3]), totalLength: file.size);
  }
}

void main() {
  late Directory directory;
  late File ledger;
  late _Remote remote;
  final track = Track.fromJson({'id': 'a', 'path': '专辑/歌曲.mp3'});
  const root = LibraryRoot(
      id: 'r',
      path: '',
      enabled: true,
      addedAt: 0,
      trackCount: 1,
      kind: 'gdrive');

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('track-download-');
    ledger = File('${directory.path}/data/saved-downloads.json');
    remote = _Remote();
  });
  tearDown(() => directory.delete(recursive: true));

  /// 每次读账本都新开一个实例：断言的是盘上的那份，不是缓存。
  Future<SavedDownloadStore> storeOnDisk() async =>
      SavedDownloadStore(() async => ledger);

  LibraryTrackDownload downloader({
    File? cache,
    int size = 3,
    bool wifiBlocked = false,
  }) =>
      LibraryTrackDownload(
        store: SavedDownloadStore(() async => ledger),
        directory: () async => '${directory.path}/下载',
        cachedFile: (_) async => cache,
        remoteFile: (_, __) async => (
          provider: remote,
          file: RemoteEntry(track.path, size: size, mtimeSec: 0),
        ),
        wifiOnlyBlocked: () async => wifiBlocked,
      );

  test('重复点击共用一次传输，已有同名文件保留', () async {
    final original =
        await File('${directory.path}/下载/歌曲.mp3').create(recursive: true);
    await original.writeAsBytes([9]);
    final downloads = downloader();
    final pending = downloads.save(track, root);
    expect(downloads.save(track, root), same(pending));
    final file = await pending;

    expect(await file.readAsBytes(), [1, 2, 3]);
    expect(file.uri.pathSegments.last, '歌曲 (2).mp3');
    expect(await original.readAsBytes(), [9]);
    expect(remote.reads, 1);
  });

  test('离线缓存可直接保存到下载目录，缓存原文件保留', () async {
    final cache = await File('${directory.path}/cache.mp3').writeAsBytes([7]);
    final file = await downloader(cache: cache).save(track, root);
    expect(await file.readAsBytes(), [7]);
    expect(await cache.readAsBytes(), [7]);
    expect(remote.reads, 0);
  });

  test('下载长度不符时清理临时文件', () async {
    await expectLater(downloader(size: 4).save(track, root),
        throwsA(isA<StorageException>()));
    expect(await Directory('${directory.path}/下载').list().toList(), isEmpty);
  });

  test('存下来记一笔账：路径、大小、所属的源；走缓存的也记', () async {
    final cache = await File('${directory.path}/cache.mp3').writeAsBytes([7]);
    final file = await downloader(cache: cache).save(track, root);

    final saved = (await (await storeOnDisk()).find('a'))!;
    expect(saved.path, file.path);
    expect(saved.rootId, 'r');
    expect(saved.bytes, 1);
    expect(saved.album, isEmpty);
  });

  test('仅 Wi-Fi 被拦、长度不符：失败就不记账', () async {
    await expectLater(
        downloader(wifiBlocked: true).save(track, root),
        throwsA(isA<StorageException>()
            .having((e) => e.code, 'code', StorageErrorCode.offline)));
    await expectLater(downloader(size: 4).save(track, root),
        throwsA(isA<StorageException>()));
    expect(await (await storeOnDisk()).all(), isEmpty);
  });

  test('账上已有且文件还在：不再传输，也不落 (2) 副本', () async {
    final downloads = downloader();
    final first = await downloads.save(track, root);
    expect((await downloads.save(track, root)).path, first.path);

    expect(remote.reads, 1);
    expect(await first.parent.list().toList(), hasLength(1));
    expect(await (await storeOnDisk()).all(), hasLength(1));
  });

  test('失败后重试成功；文件被删后再点下载会重新传输，账只留一笔', () async {
    final downloads = downloader();
    await expectLater(downloader(size: 4).save(track, root),
        throwsA(isA<StorageException>()));
    final file = await downloads.save(track, root);
    expect(await file.readAsBytes(), [1, 2, 3]);

    await file.delete();
    expect((await downloads.save(track, root)).path, file.path);
    expect(remote.reads, 3); // 失败那次也读了一回
    expect(await file.parent.list().toList(), hasLength(1));
    expect(await (await storeOnDisk()).all(), hasLength(1));
  });
}
