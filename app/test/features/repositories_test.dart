// Repository 层对着真核心跑一遍：加 root → 扫描 → 查询 → 封面 →
// 歌单 / 收藏 / 历史。这是 Dart ↔ C++ 的端到端用例，
// 核心自己的 core/tests/test_ffi_*.cpp 验的是同一批方法的 C 侧行为。
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:yinxia/core/models/playlist.dart';
import 'package:yinxia/features/library/data/library_repository.dart';
import 'package:yinxia/features/library/providers.dart'
    show libraryRepositoryProvider;
import 'package:yinxia/features/playback/data/playback_repository.dart';
import 'package:yinxia/features/playlist/data/playlist_repository.dart';
import 'package:yinxia/features/playlist/providers.dart';

import '../core_test_util.dart';

void main() {
  group('repositories',
      skip: coreLibraryAvailable ? null : kNoCoreLibraryReason, () {
    /// 造一个有两首歌 + 一张同目录封面的 root，扫完返回 repo。
    Future<(LibraryRepository, CoreFixture, String)> scannedLibrary() async {
      final f = await CoreFixture.open();
      final sep = Platform.pathSeparator;
      final music = f.sub('music');
      writeWav('$music${sep}Ann${sep}One${sep}01.wav');
      writeWav('$music${sep}Ann${sep}One${sep}02.wav');
      File('$music${sep}Ann${sep}One${sep}cover.png')
          .writeAsBytesSync(kOnePixelPng);

      final repo = LibraryRepository(f.core);
      final rootId = await repo.addRoot(music);
      await repo.startScan();
      await waitForScan(f.core);
      return (repo, f, rootId);
    }

    test('addRoot is idempotent for the same path', () async {
      final f = await CoreFixture.open();
      final repo = LibraryRepository(f.core);
      final music = f.sub('music');
      Directory(music).createSync(recursive: true);

      final first = await repo.addRoot(music);
      final second = await repo.addRoot(music);
      expect(second, first);
      expect(await repo.roots(), hasLength(1));
    });

    test('a scan fills the library and the roots list', () async {
      final (repo, _, rootId) = await scannedLibrary();

      final roots = await repo.roots();
      expect(roots, hasLength(1));
      expect(roots.single.id, rootId);
      expect(roots.single.trackCount, 2);

      final page = await repo.queryTracks();
      expect(page.total, 2);
      expect(page.items.map((t) => t.path).toSet(),
          {'Ann/One/01.wav', 'Ann/One/02.wav'});
      // 标签里没有标题，核心回退到文件名（§14.4）。
      expect(page.items.map((t) => t.title), everyElement(isNotEmpty));
    });

    test('tracks can be paged and sorted', () async {
      final (repo, _, _) = await scannedLibrary();

      final firstPage = await repo.queryTracks(
        sort: const TrackSort(field: TrackSortField.title),
        offset: 0,
        limit: 1,
      );
      // total 是过滤后的总数，不是本页条数——UI 靠它算滚动条。
      expect(firstPage.total, 2);
      expect(firstPage.length, 1);

      final descending = await repo.queryTracks(
        sort: const TrackSort(field: TrackSortField.title, descending: true),
        limit: 1,
      );
      expect(
          descending.items.single.title, isNot(firstPage.items.single.title));
    });

    test('a filter narrows the result and the total with it', () async {
      final (repo, _, rootId) = await scannedLibrary();

      final byRoot =
          await repo.queryTracks(filter: TrackFilter(rootId: rootId));
      expect(byRoot.total, 2);

      final nothing = await repo.queryTracks(
        filter: const TrackFilter(search: 'definitely-not-there'),
      );
      expect(nothing.total, 0);
      expect(nothing.isEmpty, isTrue);
    });

    test('getTrack round-trips a single track', () async {
      final (repo, _, _) = await scannedLibrary();
      final listed = (await repo.queryTracks()).items.first;
      final fetched = await repo.getTrack(listed.id);
      expect(fetched.id, listed.id);
      expect(fetched.path, listed.path);
    });

    test('getTracksById skips missing ids and splits requests over 500',
        () async {
      final (repo, _, _) = await scannedLibrary();
      final tracks = (await repo.queryTracks()).items;
      final batch = await repo.getTracksById([
        tracks.first.id,
        for (var i = 0; i < 500; i++) 'missing-$i',
        tracks.last.id,
        tracks.first.id,
        '',
      ]);
      expect(batch.keys, unorderedEquals(tracks.map((track) => track.id)));
      expect(batch[tracks.last.id]?.path, tracks.last.path);
      expect(await repo.getTracksById([]), isEmpty);
    });

    test('playlist rows retain the position of missing and repeated tracks',
        () async {
      final (repo, _, _) = await scannedLibrary();
      final tracks = (await repo.queryTracks()).items;
      PlaylistItem item(String id, {String? trackId, String? trackRef}) =>
          PlaylistItem.fromJson({
            'id': id,
            'playlistId': 'p',
            'trackId': trackId,
            'trackRef': trackRef,
          });
      final items = [
        item('1', trackId: tracks.last.id),
        item('2', trackRef: 'source:remote'),
        item('3', trackId: 'missing'),
        item('4', trackId: tracks.first.id),
        item('5', trackId: tracks.last.id),
      ];
      final container = ProviderContainer(overrides: [
        libraryRepositoryProvider.overrideWithValue(repo),
        playlistItemsProvider('p').overrideWith((ref) async => items),
      ]);
      addTearDown(container.dispose);
      final rows = await container.read(playlistTrackRowsProvider('p').future);
      expect(rows.map((row) => row.item.id), items.map((item) => item.id));
      expect(rows.map((row) => row.track?.id),
          [tracks.last.id, null, null, tracks.first.id, tracks.last.id]);
    });

    test('albums, artists and stats aggregate the same scan', () async {
      final (repo, _, rootId) = await scannedLibrary();

      final stats = await repo.stats();
      expect(stats.tracks, 2);
      expect(await repo.stats(rootId: rootId), isA<Object>());

      final albums = await repo.queryAlbums();
      expect(albums.total, greaterThanOrEqualTo(1));
      final artists = await repo.queryArtists();
      expect(artists.total, greaterThanOrEqualTo(1));
    });

    test('the folder tree mirrors the directory layout', () async {
      final (repo, _, rootId) = await scannedLibrary();
      final tree = await repo.folders(rootId);

      // 根节点自己不挂曲目，两首都在 Ann/One 下。
      expect(tree.trackCount, 0);
      expect(tree.totalTrackCount, 2);
      final ann = tree.children.single;
      expect(ann.name, 'Ann');
      expect(ann.children.single.path, 'Ann/One');
      expect(ann.children.single.trackCount, 2);
    });

    test('cover paths come back for the sidecar image', () async {
      final (repo, _, _) = await scannedLibrary();
      final track = (await repo.queryTracks()).items.first;

      final original = await repo.coverPath(track.id);
      expect(original, isNotNull);
      expect(File(original!).existsSync(), isTrue);

      final thumb = await repo.coverPath(track.id, px: 160);
      expect(thumb, isNotNull);
      expect(File(thumb!).existsSync(), isTrue);
    });

    test('album covers resolve by their aggregate coverId', () async {
      final (repo, _, _) = await scannedLibrary();
      final album = (await repo.queryAlbums()).items.first;
      expect(album.coverId, isNotNull, reason: 'sidecar 封面扫进来后聚合该带出 coverId');

      // 聚合的 coverId 与曲目路径取到的是同一张图：专辑网格不需要
      // 「专辑 → 代表曲目」那次额外查询。
      final byTrack =
          await repo.coverPath((await repo.queryTracks()).items.first.id);
      final byId = await repo.coverPathById(album.coverId!);
      expect(byId, byTrack);
      expect(File(byId!).existsSync(), isTrue);

      // 未知 id 是「没有封面」而不是错误——专辑网格对聚合与缓存失配
      // 的全部期望就是落占位图。
      expect(await repo.coverPathById('deadbeef'), isNull);
    });

    test('tracks.query filters by the album and artist keys', () async {
      // 详情页的取数路径：专辑 (albumArtist, album) 组合、艺术家 artist
      // 精确键（§7.2）。scannedLibrary 的两首没有标签——它们都属于
      // 「未知艺术家 / 未知专辑」那一堆，正好当空串键的用例。
      final (repo, _, _) = await scannedLibrary();
      final all = await repo.queryTracks();
      expect(all.total, 2);

      final untagged = await repo.queryTracks(
          filter: const TrackFilter(album: '', albumArtist: ''));
      expect(untagged.total, 2);
      expect(untagged.items.length, 2);

      // 名字不存在的专辑是 0 条，不是错误。
      final none = await repo.queryTracks(
          filter: const TrackFilter(album: 'Nope', albumArtist: 'Nobody'));
      expect(none.total, 0);
      expect(none.items, isEmpty);

      // artist 键同构；和 search 可以叠加。
      final byArtist =
          await repo.queryTracks(filter: const TrackFilter(artist: ''));
      expect(byArtist.total, 2);
      final narrowed = await repo.queryTracks(
          filter: const TrackFilter(artist: '', search: '01'));
      expect(narrowed.total, 1);
      expect(narrowed.items.single.title, '01');
    });

    test('a track with no cover yields null rather than an error', () async {
      final f = await CoreFixture.open();
      final sep = Platform.pathSeparator;
      final music = f.sub('bare');
      writeWav('$music${sep}01.wav');

      final repo = LibraryRepository(f.core);
      await repo.addRoot(music);
      await repo.startScan();
      await waitForScan(f.core);

      final track = (await repo.queryTracks()).items.single;
      // 库里大半曲目没封面是常态，UI 不该为此处理一个异常分支（§6.2 第四级）。
      expect(await repo.coverPath(track.id), isNull);
    });

    test('scan progress and done events reach the repository streams',
        () async {
      final f = await CoreFixture.open();
      final sep = Platform.pathSeparator;
      final music = f.sub('music');
      for (var i = 0; i < 5; i++) {
        writeWav('$music$sep${i.toString().padLeft(2, '0')}.wav');
      }

      final repo = LibraryRepository(f.core);
      final done = repo.scanDone.first.timeout(const Duration(seconds: 20));
      await repo.addRoot(music);
      await repo.startScan();

      final payload = await done;
      expect(payload['added'], 5);
    });

    test('cancelScan reports false when nothing is running', () async {
      final f = await CoreFixture.open();
      // 用户点取消和扫描自然结束之间有竞态，所以这不是错误。
      expect(await LibraryRepository(f.core).cancelScan(), isFalse);
    });

    test('playlists round-trip through create, add, move and remove', () async {
      final (library, f, _) = await scannedLibrary();
      final playlists = PlaylistRepository(f.core);
      final tracks = (await library.queryTracks()).items;

      final id = await playlists.create('晚上听的');
      expect((await playlists.list()).single.name, '晚上听的');

      final itemIds =
          await playlists.addItems(id, [for (final t in tracks) t.id]);
      expect(itemIds, hasLength(2));

      var items = await playlists.items(id);
      expect(items.map((i) => i.id), itemIds);

      // 把第二条挪到第一条前面。
      await playlists.moveItem(id, itemIds[1], beforeItemId: itemIds[0]);
      items = await playlists.items(id);
      expect(items.first.id, itemIds[1]);

      await playlists.rename(id, '改个名');
      expect((await playlists.list()).single.name, '改个名');

      expect(await playlists.removeItems(id, [itemIds[0]]), 1);
      expect(await playlists.items(id), hasLength(1));

      await playlists.delete(id);
      expect(await playlists.list(), isEmpty);
    });

    test('favorites toggle and list', () async {
      final (library, f, _) = await scannedLibrary();
      final playlists = PlaylistRepository(f.core);
      final track = (await library.queryTracks()).items.first;

      expect(await playlists.setFavorite(track.id, true), isTrue);
      expect((await playlists.favorites()).items.single.trackId, track.id);

      expect(await playlists.setFavorite(track.id, false), isFalse);
      expect((await playlists.favorites()).isEmpty, isTrue);
    });

    test('history and play state round-trip', () async {
      final (library, f, _) = await scannedLibrary();
      final playback = PlaybackRepository(f.core);
      final track = (await library.queryTracks()).items.first;

      // 没播过的时候要能和"播到 0 秒"区分开。
      expect((await playback.playState(track.id)).hasRecord, isFalse);

      await playback.recordPlay(track.id, positionMs: 1234);
      final entries = await playback.history();
      expect(entries, hasLength(1));
      expect(entries.single.positionMs, 1234);
      // history 的 id 是自增 rowid，第一条就是 1。这条顺带钉住 int 而不是
      // String——写成 String 的时候 asString 会兜底成空串，不会报错。
      expect(entries.single.id, 1);

      await playback.setPlayState(track.id, 5000);
      final state = await playback.playState(track.id);
      expect(state.positionMs, 5000);
      expect(state.hasRecord, isTrue);

      expect(await playback.clearHistory(), 1);
      expect(await playback.history(), isEmpty);
    });
  });
}
