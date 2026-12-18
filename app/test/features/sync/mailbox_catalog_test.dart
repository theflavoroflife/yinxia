import 'package:flutter_test/flutter_test.dart';
import 'package:yinxia/core/models/library.dart';
import 'package:yinxia/core/models/track.dart';
import 'package:yinxia/features/sync/mailbox_catalog.dart';

Track _makeTrack(String id, String path) => Track(
      id: id,
      rootId: 'r1',
      path: path,
      locator: 'gd-$id',
      contentId: null,
      title: 'Song $id',
      artist: 'Artist',
      album: 'Album',
      albumArtist: 'Artist',
      trackNo: 1,
      discNo: 1,
      year: 2024,
      genre: null,
      durationMs: 180000,
      bitrate: 320,
      sampleRate: 44100,
      channels: 2,
      format: 'mp3',
      size: 4000000,
      mtime: 1700000000,
      coverId: null,
      sourceId: null,
      remoteId: null,
      addedAt: 1700000000,
      rev: 1,
      updatedAt: 1700000000,
      deletedAt: null,
    );

void main() {
  test('encodeDriveCatalog 的指纹忽略 updatedAt 且按路径排序稳定', () {
    const roots = [
      LibraryRoot(
        id: 'r1',
        path: 'gdrive://folder/abc',
        enabled: true,
        addedAt: 100,
        trackCount: 2,
        kind: 'gdrive',
        displayName: 'Drive',
        locator: 'abc',
      ),
    ];
    final a = encodeDriveCatalog(
      roots: roots,
      tracks: [_makeTrack('2', 'b.mp3'), _makeTrack('1', 'a.mp3')],
      updatedAtMs: 1000,
    );
    final b = encodeDriveCatalog(
      roots: roots,
      tracks: [_makeTrack('1', 'a.mp3'), _makeTrack('2', 'b.mp3')],
      updatedAtMs: 99999,
    );
    expect(a.fingerprint, b.fingerprint);
    expect((a.body['tracks'] as List).first['id'], '1');

    final c = encodeDriveCatalog(
      roots: roots,
      tracks: [_makeTrack('1', 'a.mp3')],
      updatedAtMs: 99999,
    );
    expect(c.fingerprint, isNot(a.fingerprint));
  });

  test('encodeDriveCatalog 优先使用根的真实 lastScanAt 而非当前墙钟', () {
    const roots = [
      LibraryRoot(
        id: 'r1',
        path: 'gdrive://folder/abc',
        enabled: true,
        addedAt: 100,
        trackCount: 1,
        kind: 'gdrive',
        displayName: 'Drive',
        locator: 'abc',
        lastScanAt: 5000,
      ),
    ];
    final payload = encodeDriveCatalog(
      roots: roots,
      tracks: [_makeTrack('1', 'a.mp3')],
      updatedAtMs: 99999,
    );
    expect(payload.body['updatedAt'], 5000);
    expect((payload.body['roots'] as List).first['lastScanAt'], 5000);
  });
}
