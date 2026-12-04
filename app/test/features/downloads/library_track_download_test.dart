// §7.1：验证唱盘页下载落盘与离线缓存互相独立。
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:yinxia/core/models/library.dart';
import 'package:yinxia/core/models/track.dart';
import 'package:yinxia/features/downloads/library_track_download.dart';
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
    remote = _Remote();
  });
  tearDown(() => directory.delete(recursive: true));

  LibraryTrackDownload downloader({File? cache, int size = 3}) =>
      LibraryTrackDownload(
        directory: () async => '${directory.path}/下载',
        cachedFile: (_) async => cache,
        remoteFile: (_, __) async => (
          provider: remote,
          file: RemoteEntry(track.path, size: size, mtimeSec: 0),
        ),
        wifiOnlyBlocked: () async => false,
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
}
