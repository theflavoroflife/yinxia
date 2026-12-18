// design.md §24.2：静态网页端（GitHub Pages + Google Drive）用的加密曲库清单
// `catalog.yxs` 的打包与指纹计算。
//
// 原生端（Windows / Android / iOS）跑投递箱同步到 Google Drive 时，把同一个
// Google 账号下已经扫好的 Drive 音乐文件夹和曲目清单打包成 JSON，经现有的
// `sync.mailbox.sealMeta('catalog.yxs', ...)` 加密写进 `devices/<me>/catalog.yxs`。
// 用内容指纹（不含 updatedAt）去重：曲库没变时同一会话里不重复上传。
import 'dart:convert';

import 'package:crypto/crypto.dart' show sha256;

import '../../core/models/library.dart';
import '../../core/models/track.dart';
import '../library/data/library_repository.dart';

/// 打包出来的曲库清单 + 不含时间戳的内容指纹。
class DriveCatalogPayload {
  const DriveCatalogPayload({required this.body, required this.fingerprint});

  final Map<String, dynamic> body;
  final String fingerprint;
}

/// 收集 [accountId] 下所有启用的 Google Drive 根及其曲目，打成 `catalog.yxs` 的正文。
/// 没有 Drive 根或没有曲目时返回 null。
Future<DriveCatalogPayload?> buildDriveCatalog(
  LibraryRepository library, {
  required String accountId,
  required int nowMs,
}) async {
  final allRoots = await library.roots();
  final driveRoots = [
    for (final r in allRoots)
      if (r.kind == 'gdrive' && r.enabled && r.accountId == accountId) r,
  ]..sort((a, b) => a.id.compareTo(b.id));
  if (driveRoots.isEmpty) return null;

  final tracks = <Track>[];
  for (final root in driveRoots) {
    var offset = 0;
    while (true) {
      final page = await library.queryTracks(
        filter: TrackFilter(rootId: root.id),
        dedupe: false,
        offset: offset,
        limit: 500,
      );
      tracks.addAll(page.items);
      offset += page.items.length;
      if (page.items.isEmpty || offset >= page.total) break;
    }
  }

  return encodeDriveCatalog(
    roots: driveRoots,
    tracks: tracks,
    updatedAtMs: nowMs,
  );
}

/// 纯函数封装（给单测直接调用）。
DriveCatalogPayload encodeDriveCatalog({
  required List<LibraryRoot> roots,
  required List<Track> tracks,
  required int updatedAtMs,
}) {
  final stableRoots = [
    for (final r in roots)
      <String, dynamic>{
        'id': r.id,
        'kind': r.kind,
        'path': r.path,
        'displayName': r.displayName ?? '',
        'locator': r.locator ?? '',
        'priority': r.priority,
        'addedAt': r.addedAt,
      },
  ];
  // 每个根携带其真实扫描时间戳（lastScanAt），避免未重扫的旧设备发布 catalog.yxs 时
  // 用当前墙钟冒充「最新」覆盖掉其他设备刚扫出的新增或删除结果。
  var maxScanAt = 0;
  final rootList = <Map<String, dynamic>>[];
  for (var i = 0; i < roots.length; i++) {
    final scanAt = roots[i].lastScanAt > 0 ? roots[i].lastScanAt : updatedAtMs;
    if (roots[i].lastScanAt > maxScanAt) maxScanAt = roots[i].lastScanAt;
    rootList.add({
      ...stableRoots[i],
      'lastScanAt': scanAt,
    });
  }
  final effectiveUpdatedAt = maxScanAt > 0 ? maxScanAt : updatedAtMs;
  final sortedTracks = [...tracks]..sort((a, b) {
      final byRoot = a.rootId.compareTo(b.rootId);
      if (byRoot != 0) return byRoot;
      return a.path.compareTo(b.path);
    });
  final trackList = [
    for (final t in sortedTracks)
      <String, dynamic>{
        'id': t.id,
        'rootId': t.rootId,
        'path': t.path,
        'locator': t.locator,
        'contentId': t.contentId,
        'title': t.title,
        'artist': t.artist,
        'album': t.album,
        'albumArtist': t.albumArtist,
        'trackNo': t.trackNo,
        'discNo': t.discNo,
        'year': t.year,
        'genre': t.genre,
        'durationMs': t.durationMs,
        'bitrate': t.bitrate,
        'sampleRate': t.sampleRate,
        'channels': t.channels,
        'format': t.format,
        'size': t.size,
        'mtime': t.mtime,
        'coverId': t.coverId,
        'sourceId': t.sourceId,
        'remoteId': t.remoteId,
        'addedAt': t.addedAt,
        'rev': t.rev,
        'updatedAt': t.updatedAt,
      },
  ];

  // 指纹不含 updatedAt / lastScanAt：只要曲目和根列表没变，下一轮同步就跳过重写。
  final stable = <String, dynamic>{
    'version': 1,
    'roots': stableRoots,
    'tracks': trackList,
  };
  final fingerprint =
      sha256.convert(utf8.encode(jsonEncode(stable))).toString();
  final body = <String, dynamic>{
    'version': 1,
    'updatedAt': effectiveUpdatedAt,
    'roots': rootList,
    'tracks': trackList,
  };
  return DriveCatalogPayload(body: body, fingerprint: fingerprint);
}
