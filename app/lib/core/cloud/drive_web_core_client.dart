// design.md §24.3：静态网页端（GitHub Pages + Google Drive）的 CoreClient 实现。
//
// 不连接任何音匣后台服务器：
//   · 启动和刷新时从 Google Drive `appDataFolder/yinxia-sync/v1/lib-<id>/devices/`
//     拉取所有设备的 `catalog.yxs`、快照和分段，用 [CloudCrypto]（浏览器 Web Crypto）
//     解密后合进 [CloudLibraryStore]；
//   · 收藏、歌单、播放历史、播放进度的写操作立刻更新内存，并防抖发布自己的
//     `seg-*.yxs` + `device.yxs` 回 Drive，和其他原生设备双向同步；
//   · 歌词先查 Drive 同目录同名 `.lrc`，再兜底 LRCLIB（支持浏览器跨域）。
//
// 纯 Dart，不 import dart:io，也不 import package:web，全部逻辑可在 Dart VM 单测。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import '../../app_version.dart';
import '../../features/sync/mailbox_layout.dart';
import '../core_client.dart';
import '../ffi/core_methods.dart';
import '../models/json.dart';
import '../models/lyrics.dart';
import '../web/web_core_client.dart' show WebLyricsClient;
import 'cloud_library_store.dart';
import 'drive_web_api.dart';
import 'lrc_parser.dart';
import 'yxs_codec.dart';

class DriveWebCoreClient implements CoreClient, WebLyricsClient {
  DriveWebCoreClient({
    required DriveWebApi drive,
    required CloudHttpClient http,
    required CloudCrypto crypto,
    required Uint8List syncKey,
    required String libraryId,
    required String deviceId,
    String deviceName = '网页浏览器',
    Duration flushDebounce = const Duration(seconds: 3),
    DateTime Function()? now,
  })  : _drive = drive,
        _http = http,
        _crypto = crypto,
        _syncKey = syncKey,
        _libraryId = libraryId,
        _deviceId = deviceId,
        _deviceName = deviceName,
        _flushDebounce = flushDebounce,
        _now = now ?? DateTime.now,
        store = CloudLibraryStore(deviceId: deviceId, now: now);

  final DriveWebApi _drive;
  final CloudHttpClient _http;
  final CloudCrypto _crypto;
  final Uint8List _syncKey;
  final String _libraryId;
  final String _deviceId;
  final String _deviceName;
  final Duration _flushDebounce;
  final DateTime Function() _now;

  final CloudLibraryStore store;

  final _events = StreamController<CoreEvent>.broadcast();
  final _lyricsCache = <String, Lyrics>{};
  Timer? _flushTimer;
  Future<void>? _flushInFlight;
  bool _disposed = false;

  String get libraryId => _libraryId;
  String get deviceId => _deviceId;
  int lastSyncAtMs = 0;
  String? lastSyncError;

  @override
  Stream<CoreEvent> get events => _events.stream;

  String get _libraryDir =>
      MailboxLayout.libraryDir(MailboxLayout.googleSyncHome, _libraryId);

  String get _devicesDir => MailboxLayout.devicesDir(_libraryDir);

  /// 从 Google Drive 拉取所有设备的 `catalog.yxs` 和投递箱分段 / 快照。
  Future<void> syncFromDrive() async {
    if (_disposed) return;
    try {
      await flushChanges();
      final devDirs = await _drive.listAppDataDir(_devicesDir);
      final peerEntries = <({String author, List<DriveFileEntry> files})>[];

      for (final d in devDirs) {
        if (!d.isFolder || d.name.isEmpty) continue;
        final files = await _drive.listAppDataDir('$_devicesDir/${d.name}');
        peerEntries.add((author: d.name, files: files));
      }

      // 第一遍：先加载所有设备的 catalog.yxs，让曲目全部就位，再应用收藏 / 歌单。
      for (final peer in peerEntries) {
        for (final f in peer.files) {
          if (f.isFolder || f.name != MailboxLayout.catalogMeta) continue;
          try {
            final blob = await _drive.downloadFileBytes(f.id);
            final body = await openMetaYxs(
              _crypto,
              key: _syncKey,
              libraryId: _libraryId,
              author: peer.author,
              fileName: f.name,
              expectedKind: 'catalog',
              blob: blob,
            );
            store.loadCatalog(body);
          } on Object {
            // 坏文件 / 解不开跳过，不影响其他设备。
          }
        }
      }

      // 第二遍：合入所有设备（含本设备过去发出去的）的快照和分段。
      for (final peer in peerEntries) {
        await _ingestPeer(peer.author, peer.files);
      }

      store.retryPending();
      lastSyncAtMs = _now().millisecondsSinceEpoch;
      lastSyncError = null;
      _emitLibraryChanged();
    } on Object catch (e) {
      lastSyncError = '$e';
      rethrow;
    }
  }

  Future<void> _ingestPeer(String author, List<DriveFileEntry> files) async {
    final last = store.peerCursors[author] ?? 0;
    final snaps = <({int upTo, DriveFileEntry file})>[];
    final segs = <({int from, int to, DriveFileEntry file})>[];
    var maxPublished = 0;

    for (final f in files) {
      if (f.isFolder) continue;
      final upTo = MailboxLayout.parseSnapshot(f.name);
      if (upTo != null) {
        snaps.add((upTo: upTo, file: f));
        if (upTo > maxPublished) maxPublished = upTo;
        continue;
      }
      final seg = MailboxLayout.parseSegment(f.name);
      if (seg != null) {
        segs.add((from: seg.from, to: seg.to, file: f));
        if (seg.to > maxPublished) maxPublished = seg.to;
      }
    }

    if (author == _deviceId) {
      store.seedLocalSeq(maxPublished);
    }

    segs.sort((a, b) => a.from.compareTo(b.from));
    snaps.sort((a, b) => b.upTo.compareTo(a.upTo));

    final newerSegs = [
      for (final s in segs)
        if (s.to > last) s
    ];
    final needSnap = newerSegs.isEmpty || newerSegs.first.from > last + 1;
    var cursor = last;

    if (needSnap && snaps.isNotEmpty) {
      final snap = snaps.first;
      if (snap.upTo > cursor) {
        try {
          final blob = await _drive.downloadFileBytes(snap.file.id);
          final decoded = await openMailboxFileYxs(
            _crypto,
            key: _syncKey,
            libraryId: _libraryId,
            author: author,
            fileName: snap.file.name,
            blob: blob,
          );
          final fresh = [
            for (final c in decoded.changes)
              if (asInt(c['seq']) > cursor) c,
          ];
          store.applyChanges(fresh);
          if (decoded.to > cursor) cursor = decoded.to;
        } on Object {
          // 跳过坏快照。
        }
      }
    }

    for (final s in segs) {
      if (s.to <= cursor) continue;
      try {
        final blob = await _drive.downloadFileBytes(s.file.id);
        final decoded = await openMailboxFileYxs(
          _crypto,
          key: _syncKey,
          libraryId: _libraryId,
          author: author,
          fileName: s.file.name,
          blob: blob,
        );
        final fresh = [
          for (final c in decoded.changes)
            if (asInt(c['seq']) > cursor) c,
        ];
        store.applyChanges(fresh);
        if (decoded.to > cursor) cursor = decoded.to;
      } on Object {
        // 跳过坏分段，不推进游标。
      }
    }

    store.peerCursors[author] = cursor;
  }

  /// 立刻把本机待发布的变更写回 Google Drive。
  Future<void> flushChanges() {
    _flushTimer?.cancel();
    _flushTimer = null;
    if (_disposed || !store.hasPendingPublish) return Future.value();
    final running = _flushInFlight;
    if (running != null) return running;
    return _flushInFlight =
        _doFlush().whenComplete(() => _flushInFlight = null);
  }

  Future<void> _doFlush() async {
    final batch = store.drainOutbox();
    if (batch.changes.isEmpty) return;
    try {
      final nowMs = _now().millisecondsSinceEpoch;
      final seg = await buildSegmentYxs(
        _crypto,
        key: _syncKey,
        libraryId: _libraryId,
        author: _deviceId,
        appVersion: appVersion,
        nowMs: nowMs,
        from: batch.from,
        to: batch.to,
        changes: batch.changes,
      );
      final myDir = MailboxLayout.deviceDir(_libraryDir, _deviceId);
      await _drive.writeAppDataBytes('$myDir/${seg.name}', seg.data);

      final card = <String, dynamic>{
        'name': _deviceName,
        'platform': 'web',
        'lastSeenAt': nowMs,
        'app': appVersion,
      };
      final sealedDevice = await sealMetaYxs(
        _crypto,
        key: _syncKey,
        libraryId: _libraryId,
        author: _deviceId,
        fileName: MailboxLayout.deviceMeta,
        kind: 'device',
        appVersion: appVersion,
        nowMs: nowMs,
        body: card,
      );
      await _drive.writeAppDataBytes(
          '$myDir/${MailboxLayout.deviceMeta}', sealedDevice);
      store.peerCursors[_deviceId] = batch.to;
      lastSyncAtMs = nowMs;
      lastSyncError = null;
    } on Object catch (e) {
      // 写失败放回队列，下次再推。
      store.restoreOutbox(batch.changes);
      lastSyncError = '$e';
      rethrow;
    }
  }

  void _scheduleFlush() {
    if (_disposed || !store.hasPendingPublish) return;
    _flushTimer?.cancel();
    _flushTimer = Timer(_flushDebounce, () {
      _flushTimer = null;
      unawaited(flushChanges().catchError((Object _) {}));
    });
  }

  /// 一首歌的 Google Drive fileId（给音频代理 / Blob 播放用）。
  String? fileIdOf(String trackId) => store.fileIdOf(trackId);

  /// 一首歌的格式（给音频代理 / Blob 补标准 MIME 类型）。
  String? formatOf(String trackId) => store.formatOf(trackId);

  /// 一首歌的文件总字节数（给 Service Worker 补全 206 Content-Range）。
  int sizeOf(String trackId) => store.sizeOf(trackId);

  @override
  Future<Lyrics?> lyrics(String trackId) async {
    final cached = _lyricsCache[trackId];
    if (cached != null) return cached;

    // 1. 先找 Google Drive 同目录同名 .lrc。
    final loc = store.driveLocationOf(trackId);
    if (loc != null) {
      try {
        final raw = await _drive.readSiblingLrc(
          rootFolderId: loc.rootFolderId,
          trackRelativePath: loc.relativePath,
        );
        if (raw != null && raw.trim().isNotEmpty) {
          final parsed = parseLrc(raw, source: 'sidecar');
          if (parsed.lines.isNotEmpty) {
            _lyricsCache[trackId] = parsed;
            return parsed;
          }
        }
      } on Object {
        // 找不到或出错继续兜底 LRCLIB。
      }
    }

    // 2. 兜底 LRCLIB（公开 CORS 接口）。
    try {
      final data = store.getTrack(trackId);
      final t = data['track'] as Map<String, dynamic>;
      final title = asString(t['title']).trim();
      final artist = asString(t['artist']).trim();
      final album = asString(t['album']).trim();
      final durationSec = (asInt(t['durationMs']) / 1000).round();
      if (title.isNotEmpty) {
        final uri = Uri.https('lrclib.net', '/api/get', {
          'track_name': title,
          if (artist.isNotEmpty) 'artist_name': artist,
          if (album.isNotEmpty) 'album_name': album,
          if (durationSec > 0) 'duration': '$durationSec',
        });
        final res = await _http.request('GET', uri);
        if (res.status == 200) {
          final decoded = jsonDecode(res.bodyText);
          if (decoded is Map<String, dynamic>) {
            final synced = asString(decoded['syncedLyrics']);
            final plain = asString(decoded['plainLyrics']);
            final text = synced.trim().isNotEmpty ? synced : plain;
            if (text.trim().isNotEmpty) {
              final parsed = parseLrc(
                text,
                source: 'online',
                provider: 'lrclib',
                providerName: 'LRCLIB',
              );
              if (parsed.lines.isNotEmpty) {
                _lyricsCache[trackId] = parsed;
                return parsed;
              }
            }
          }
        }
      }
    } on Object {
      // 在线歌词失败不算错。
    }

    _lyricsCache[trackId] = Lyrics.none;
    return Lyrics.none;
  }

  @override
  Future<Map<String, dynamic>> call(
    String method, [
    Map<String, dynamic> args = const <String, dynamic>{},
  ]) async {
    switch (method) {
      case CoreMethods.appInfo:
        return {
          'name': '音匣云端（Google Drive）',
          'abiVersion': 'cloud-web-1',
          'version': appVersion,
          'coreVersion': 'cloud-web',
          'platform': 'web-drive',
          'dataDir': '',
        };
      case CoreMethods.libraryRoots:
        return store.listRoots();
      case CoreMethods.libraryStats:
        return store.stats(rootId: asStringOrNull(args['rootId']));
      case CoreMethods.libraryTracksQuery:
        return store.queryTracks(args);
      case CoreMethods.libraryTracksGet:
        return store.getTrack(asString(args['id']));
      case CoreMethods.libraryTracksGetMany:
        final ids = [
          for (final id in (args['ids'] as List? ?? const []))
            if (id is String) id,
        ];
        return store.getTracksMany(ids);
      case CoreMethods.libraryTracksAlternates:
        return store.alternates(asString(args['id']));
      case CoreMethods.libraryAlbumsQuery:
        return store.queryAlbums(args);
      case CoreMethods.libraryArtistsQuery:
        return store.queryArtists(args);
      case CoreMethods.libraryScanStatus:
        return {
          'state': 'idle',
          'total': 0,
          'scanned': 0,
          'added': 0,
          'updated': 0,
          'removed': 0,
          'unchanged': 0,
        };
      case CoreMethods.coverGet:
        return {'path': null};
      case CoreMethods.lyricsGet:
        final l = await lyrics(asString(args['trackId'])) ?? Lyrics.none;
        return l.toJson();
      case CoreMethods.lyricsParse:
        final parsed = parseLrc(asString(args['text']), source: 'online');
        return parsed.toJson();

      // —— 歌单 & 收藏 ——
      case CoreMethods.playlistList:
        return store.listPlaylists();
      case CoreMethods.playlistItems:
        return store.listPlaylistItems(asString(args['id']));
      case CoreMethods.playlistCreate:
        final res = store.createPlaylist(
          asString(args['name']),
          localOnly: asBool(args['localOnly']),
        );
        _scheduleFlush();
        return res;
      case CoreMethods.playlistRename:
        final res =
            store.renamePlaylist(asString(args['id']), asString(args['name']));
        _scheduleFlush();
        return res;
      case CoreMethods.playlistDelete:
        final res = store.deletePlaylist(asString(args['id']));
        _scheduleFlush();
        return res;
      case CoreMethods.playlistSetLocalOnly:
        final res = store.setPlaylistLocalOnly(
            asString(args['id']), asBool(args['localOnly']));
        _scheduleFlush();
        return res;
      case CoreMethods.playlistAddItems:
        final trackIds = [
          for (final id in (args['trackIds'] as List? ?? const []))
            if (id is String) id,
        ];
        final res = store.addPlaylistItems(
          asString(args['id']),
          trackIds,
          afterItemId: asStringOrNull(args['after']),
        );
        _scheduleFlush();
        return res;
      case CoreMethods.playlistRemoveItems:
        final itemIds = [
          for (final id in (args['itemIds'] as List? ?? const []))
            if (id is String) id,
        ];
        final res = store.removePlaylistItems(asString(args['id']), itemIds);
        _scheduleFlush();
        return res;
      case CoreMethods.playlistMoveItem:
        final res = store.movePlaylistItem(
          asString(args['id']),
          asString(args['itemId']),
          beforeItemId: asStringOrNull(args['beforeItemId']),
          afterItemId: asStringOrNull(args['afterItemId']),
        );
        _scheduleFlush();
        return res;
      case CoreMethods.favoriteList:
        return store.listFavorites(
          offset: asInt(args['offset']),
          limit: asInt(args['limit'], 200),
        );
      case CoreMethods.favoriteSet:
        final res =
            store.setFavorite(asString(args['trackId']), asBool(args['value']));
        _scheduleFlush();
        return res;

      // —— 历史 & 进度 ——
      case CoreMethods.historyList:
        return store.listHistory(
          offset: asInt(args['offset']),
          limit: asInt(args['limit'], 200),
        );
      case CoreMethods.historyRecord:
        final res = store.recordHistory(
          asString(args['trackId']),
          playedAt: asIntOrNull(args['playedAt']),
          positionMs: asInt(args['positionMs']),
        );
        _scheduleFlush();
        return res;
      case CoreMethods.historyClear:
        return store.clearHistory(before: asIntOrNull(args['before']));
      case CoreMethods.playstateGet:
        return store.getPlayState(asString(args['trackId']));
      case CoreMethods.playstateSet:
        final res = store.setPlayState(
            asString(args['trackId']), asInt(args['positionMs']));
        _scheduleFlush();
        return res;

      default:
        throw CoreException(
          CoreErrorCodes.methodNotAllowed,
          '静态网页端不支持方法：$method',
        );
    }
  }

  void _emitLibraryChanged() {
    if (_events.isClosed) return;
    _events.add(CoreEvent(CoreEvents.libraryChanged, const {'scope': ''}));
  }

  @override
  Future<void> dispose({
    Duration scanDrainTimeout = const Duration(seconds: 5),
  }) async {
    _disposed = true;
    _flushTimer?.cancel();
    _flushTimer = null;
    if (!_events.isClosed) await _events.close();
  }
}
