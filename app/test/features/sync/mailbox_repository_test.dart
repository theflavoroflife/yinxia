// 投递箱同步的 FFI 封装（design.md §19.12）对着真核心：建库 → 交密钥 → 收藏 →
// 打包 → 另一个库解开合并，顺带发布进度、对端台账、元信息文件和「仅本机」。
// 合并规则本身在 core/tests/test_sync_mailbox.cpp / test_sync_roots.cpp。
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:yinxia/core/ffi/core_client.dart';
import 'package:yinxia/features/library/data/library_repository.dart';
import 'package:yinxia/features/playlist/data/playlist_repository.dart';
import 'package:yinxia/features/sync/data/mailbox_repository.dart';
import 'package:yinxia/features/sync/mailbox_layout.dart';

import '../../core_test_util.dart';

void main() {
  group('mailbox repository',
      skip: coreLibraryAvailable ? null : kNoCoreLibraryReason, () {
    /// 一个扫过同一首歌的库（两边 content_id 相同，收藏按 `cid:` 身份找回）。
    Future<(CoreFixture, String, MailboxRepository)> libraryWithSong() async {
      final f = await CoreFixture.open();
      final sep = Platform.pathSeparator;
      final music = f.sub('music');
      writeWav('$music${sep}Ann${sep}One${sep}01.wav');
      final library = LibraryRepository(f.core);
      await library.addRoot(music);
      await library.startScan();
      await waitForScan(f.core);
      final song = (await library.queryTracks()).items.single.id;
      return (f, song, MailboxRepository(f.core));
    }

    test('两个库经 build → ingest 同步收藏和歌单；仅本机的不出来', () async {
      final (a, aSong, repoA) = await libraryWithSong();
      final (b, bSong, repoB) = await libraryWithSong();
      final playlistsA = PlaylistRepository(a.core);
      final library = await repoA.createLibrary('correct horse battery staple');
      expect(library.libraryJson, contains('"format":"yinxia-sync"'));
      expect(library.key, isNotEmpty);
      await repoA.setKey(
          key: library.key, libraryId: library.libraryId, appVersion: '0.2.0');
      final statusA = await repoA.status();
      expect(statusA.hasKey, isTrue);
      expect(statusA.libraryId, library.libraryId);
      expect(statusA.retiredDeviceIds, isEmpty);

      await playlistsA.setFavorite(aSong, true);
      final road = await playlistsA.create('Road');
      await playlistsA.addItems(road, [aSong]);
      final secret = await playlistsA.create('Secret', localOnly: true);
      expect(
          (await playlistsA.list())
              .where((p) => p.id == secret)
              .single
              .localOnly,
          isTrue);

      final seg = await repoA.build(afterSeq: 0);
      expect(seg.count, 3); // 收藏 + 歌单 + 条目；仅本机歌单不写 change_log
      expect(seg.from, statusA.latestSeq + 1);
      expect(seg.to, statusA.latestSeq + 3);
      expect(seg.name, 'seg-${_padded(seg.from)}-${_padded(seg.to)}.yxs');

      // B 用同一份 library.json 和口令拿到同一把密钥。
      final unlocked = await repoB.unlockLibrary(library.libraryJson, 'wrong');
      expect(unlocked.ok, isFalse);
      final right = await repoB.unlockLibrary(
          library.libraryJson, 'correct horse battery staple');
      expect(right.ok, isTrue);
      expect(right.key, library.key);
      await repoB.setKey(key: right.key!, libraryId: right.libraryId);

      final report = await repoB.ingest(
          author: statusA.deviceId, name: seg.name!, data: seg.data!);
      expect(report.failed, 0);
      expect(report.applied, 3);
      expect(report.to, seg.to);
      final playlistsB = PlaylistRepository(b.core);
      expect(
          (await playlistsB.favorites()).items.map((f) => f.trackId), [bSong]);
      expect((await playlistsB.list()).map((p) => p.name), ['Road']);
      expect((await playlistsB.items(road)).single.trackId, bSong);
      // 再解一次同一份：全在游标之前，一条都不再应用。
      final again = await repoB.ingest(
          author: statusA.deviceId, name: seg.name!, data: seg.data!);
      expect(again.applied, 0);
      expect(again.skipped, 3);
      expect((await repoB.peers()).single.lastSeq, seg.to);

      // 密钥不对：tampered，不是 internal。
      final other = await repoA.createLibrary('another passphrase');
      await repoB.setKey(key: other.key, libraryId: other.libraryId);
      await expectLater(
        repoB.ingest(
            author: statusA.deviceId, name: seg.name!, data: seg.data!),
        throwsA(isA<CoreException>()
            .having((e) => e.code, 'code', CoreErrorCodes.tampered)),
      );
    });

    test('发布进度每个位置一份；换设备 id 清零并记下旧身份', () async {
      final (f, song, repo) = await libraryWithSong();
      await repo.setKey(key: _anyKey, libraryId: 'lib-test');
      expect((await repo.pubCursor('acct-1')).seq, 0);
      await repo.setPubCursor('acct-1', 42);
      await repo.setPubCursor('acct-2', 7);
      final cursor = await repo.pubCursor('acct-1');
      expect(cursor.seq, 42);
      // 扫描写的 tracks 行不同步，不算；收藏才算。
      expect(cursor.logRows, 0);
      expect(cursor.latestSeq, greaterThan(0));
      await PlaylistRepository(f.core).setFavorite(song, true);
      expect((await repo.pubCursor('acct-1')).logRows, 1);

      final before = await repo.status();
      final rotated = await repo.rotateDeviceId();
      expect(rotated.previous, before.deviceId);
      final after = await repo.status();
      expect(after.deviceId, rotated.deviceId);
      expect(after.retiredDeviceIds, [before.deviceId]);
      expect((await repo.pubCursor('acct-1')).seq, 0);

      await repo.setPubCursor('acct-1', 3);
      expect(await repo.clearPubCursors(), 1);
      // 换成另一个库也清；同一个库再 setKey 不清。
      await repo.setPubCursor('acct-1', 5);
      await repo.setKey(key: _anyKey, libraryId: 'lib-test');
      expect((await repo.pubCursor('acct-1')).seq, 5);
      await repo.setKey(key: _anyKey, libraryId: 'lib-other');
      expect((await repo.pubCursor('acct-1')).seq, 0);
      await repo.clearKey();
      expect((await repo.status()).hasKey, isFalse);
    });

    test('对端台账只改给了值的字段；元信息文件封得开、换个作者解不开', () async {
      final (_, _, repo) = await libraryWithSong();
      await repo.setKey(key: _anyKey, libraryId: 'lib-test');
      final me = (await repo.status()).deviceId;
      await repo.touchPeer('dev-peer', name: '书房', platform: 'windows');
      await repo.touchPeer('dev-peer', ackedSeq: 9);
      final peer = (await repo.peers()).single;
      expect(peer.deviceId, 'dev-peer');
      expect(peer.name, '书房');
      expect(peer.platform, 'windows');
      expect(peer.ackedSeq, 9);
      expect(peer.lastSeq, 0);
      await repo.hidePeer('dev-peer', true);
      expect((await repo.peers()).single.hidden, isTrue);

      final sealed = await repo.sealMeta(MailboxLayout.cursorsMeta, {
        'peers': {me: 12},
        'updatedAt': 123,
      });
      final body = await repo.openMeta(
          author: me, name: MailboxLayout.cursorsMeta, data: sealed);
      expect(body['peers'], {me: 12});
      await expectLater(
        repo.openMeta(
            author: 'dev-peer', name: MailboxLayout.cursorsMeta, data: sealed),
        throwsA(isA<CoreException>()
            .having((e) => e.code, 'code', CoreErrorCodes.tampered)),
      );
      await expectLater(
          repo.sealMeta('notes.yxs', const {}), throwsA(isA<CoreException>()));
    });

    test('播放接力：本机那一行写了读得回来；别的设备的记录照卡片里的样子合并、对到本机的曲目', () async {
      final (_, song, repo) = await libraryWithSong();
      final me = (await repo.status()).deviceId;

      // 曲目不在库里：行不动。本机从来没有过那一行：「没在播」的空写也写不进。
      expect(
          await repo.setNowPlaying(
              trackId: 'no-such-track', positionMs: 1000, playing: true),
          isFalse);
      expect(await repo.ownNowPlaying(), isNull);
      expect(await repo.setNowPlaying(positionMs: 0, playing: false), isFalse);

      expect(
          await repo.setNowPlaying(
              trackId: song,
              positionMs: 65000,
              playing: true,
              ratePermille: 1500,
              durationMs: 200000,
              queueIds: [song]),
          isTrue);
      final own = (await repo.ownNowPlaying())!;
      expect(own['playing'], isTrue);
      expect(own['positionMs'], 65000);
      expect(own['ratePermille'], 1500);
      expect(own['capturedAt'], greaterThan(0));
      expect(own['queue'], hasLength(1));

      final listed = await repo.listNowPlaying();
      expect(listed.now, greaterThan(0));
      expect(listed.items.single.deviceId, me);
      expect(listed.items.single.mine, isTrue);
      expect(listed.items.single.trackId, song);
      expect(listed.items.single.playing, isTrue);

      // 试听在线曲（不给曲目）：只标成没在播，曲目 / 进度留着。
      expect(await repo.setNowPlaying(positionMs: 0, playing: false), isTrue);
      final idle = (await repo.ownNowPlaying())!;
      expect(idle['playing'], isFalse);
      expect(idle['positionMs'], 65000);

      // 别的设备的卡片：记录对到本机的同一首歌上。
      final card = Map<String, dynamic>.from(own);
      await repo.mergeNowPlaying('dev-peer', name: '手机', record: card);
      var items = (await repo.listNowPlaying()).items;
      final peer = items.singleWhere((i) => i.deviceId == 'dev-peer');
      expect(peer.mine, isFalse);
      expect(peer.name, '手机');
      expect(peer.trackId, song);
      expect(peer.trackTitle, listed.items.single.trackTitle);
      expect(peer.playing, isTrue);
      expect(peer.capturedAt, own['capturedAt']);
      final resolved = await repo.resolveNowPlaying('dev-peer');
      expect(resolved.trackId, song);
      expect(resolved.queueIds, [song]);
      // 本机那一行不受别人的卡片影响。
      expect((await repo.ownNowPlaying())!['playing'], isFalse);

      // 更旧的卡片不覆盖；卡片里没有这个键（或者形状不认识）= 它不再上报，行删掉。
      final stale = Map<String, dynamic>.from(card)..['capturedAt'] = 1;
      await repo.mergeNowPlaying('dev-peer', record: stale);
      var again = (await repo.listNowPlaying())
          .items
          .singleWhere((i) => i.deviceId == 'dev-peer');
      expect(again.capturedAt, card['capturedAt']);
      await repo.mergeNowPlaying('dev-peer', record: {'nope': 1});
      expect(
          (await repo.listNowPlaying())
              .items
              .where((i) => i.deviceId == 'dev-peer'),
          isEmpty);

      // 在设备列表里隐藏了的设备，列表里标出来（界面据此不给接力）。
      await repo.touchPeer('dev-peer', name: '手机');
      await repo.hidePeer('dev-peer', true);
      await repo.mergeNowPlaying('dev-peer', name: '手机', record: card);
      again = (await repo.listNowPlaying())
          .items
          .singleWhere((i) => i.deviceId == 'dev-peer');
      expect(again.hidden, isTrue);
    });

    test('从仅本机改回同步会换 id，返回值要跟着换', () async {
      final (f, _, _) = await libraryWithSong();
      final playlists = PlaylistRepository(f.core);
      final id = await playlists.create('Mix', localOnly: true);
      final back = await playlists.setLocalOnly(id, false);
      expect(back, isNot(id));
      final lists = await playlists.list();
      expect(lists.map((p) => p.id), [back]);
      expect(lists.single.localOnly, isFalse);
      final again = await playlists.setLocalOnly(back, true);
      expect(again, back, reason: '打开仅本机不换 id');
      expect((await playlists.list()).single.localOnly, isTrue);
    });
  });
}

/// 密钥只要形状对（32 字节的 base64）就行，这几条用例不真的加解密。
final _anyKey = base64Encode(List<int>.filled(32, 7));

String _padded(int seq) => seq.toString().padLeft(12, '0');
