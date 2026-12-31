// design.md §24.3：纯 Dart 内存曲库与投递箱 LWW 合并引擎。
//
// 没有 SQLite、没有 C++ 核心：所有数据都来自 Google Drive 的 `catalog.yxs`（Drive
// 根与曲目清单）和所有设备的投递箱分段 / 快照（favorites / playlists / playlist_items /
// history / playstate / roots）。
//
// 冲突裁决与身份解析和 C++ 核心（core/src/sync/apply.cpp、db/track_identity.cpp）
// 保持一致：
//   · LWW：`updatedAt` 大者胜，相同比 `deviceId` 字典序大者胜；
//   · 曲目身份：root:<rootId>:<path> → contentId → sourceId+remoteId → 指纹（时长 ±2s）；
//   · 歌单 `detach`：收到后标记 localOnly，此后拒绝一切入站变更；
//   · 本地修改立刻落内存，并记入 outbox（带单调 seq 与单调时钟），由上层打包发布。
library;

import 'dart:math';

import 'package:yinxia/l10n/yx_l10n.dart';

import '../../features/library/data/library_repository.dart'
    show dailyShuffleKey;
import '../core_client.dart' show CoreErrorCodes, CoreException;
import '../models/json.dart';
import '../models/library.dart';
import '../models/track.dart';
import '../pinyin.dart' show matchesSearchFields;

/// 浏览器免登录导入的本机音频描述（由 `browser_local_files.dart` 解析并传入）。
class LocalBrowserTrackInput {
  const LocalBrowserTrackInput({
    required this.relativePath,
    required this.audioUrl,
    required this.title,
    this.artist = '',
    this.album = '',
    this.trackNo = 0,
    this.durationMs = 0,
    this.format = '',
    this.size = 0,
    this.mtime = 0,
    this.coverUrl,
    this.lrcText,
  });

  final String relativePath;
  final String audioUrl;
  final String title;
  final String artist;
  final String album;
  final int trackNo;
  final int durationMs;
  final String format;
  final int size;
  final int mtime;
  final String? coverUrl;
  final String? lrcText;
}

class _FavRow {
  _FavRow({
    required this.trackId,
    this.trackRef,
    required this.addedAt,
    required this.rev,
    required this.updatedAt,
    required this.deviceId,
    this.deletedAt,
  });

  final String trackId;
  String? trackRef;
  int addedAt;
  int rev;
  int updatedAt;
  String deviceId;
  int? deletedAt;
}

class _PlaylistRow {
  _PlaylistRow({
    required this.id,
    required this.name,
    required this.sortKey,
    required this.createdAt,
    required this.rev,
    required this.updatedAt,
    required this.deviceId,
    this.deletedAt,
    this.localOnly = false,
  });

  final String id;
  String name;
  String sortKey;
  int createdAt;
  int rev;
  int updatedAt;
  String deviceId;
  int? deletedAt;
  bool localOnly;
}

class _PlaylistItemRow {
  _PlaylistItemRow({
    required this.id,
    required this.playlistId,
    this.trackId,
    this.trackRef,
    required this.sortKey,
    required this.addedAt,
    required this.rev,
    required this.updatedAt,
    required this.deviceId,
    this.deletedAt,
  });

  final String id;
  final String playlistId;
  String? trackId;
  String? trackRef;
  String sortKey;
  int addedAt;
  int rev;
  int updatedAt;
  String deviceId;
  int? deletedAt;
}

class _HistoryRow {
  _HistoryRow({
    required this.id,
    this.trackId,
    this.trackRef,
    required this.playedAt,
    required this.positionMs,
    required this.deviceId,
  });

  final int id;
  String? trackId;
  final String? trackRef;
  final int playedAt;
  final int positionMs;
  final String deviceId;
}

class _PlayStateRow {
  _PlayStateRow({
    required this.trackId,
    required this.positionMs,
    required this.updatedAt,
    required this.deviceId,
  });

  final String trackId;
  int positionMs;
  int updatedAt;
  String deviceId;
}

class CloudLibraryStore {
  static const browserLocalRootId = 'browser-local-root';

  CloudLibraryStore({
    required this.deviceId,
    DateTime Function()? now,
  }) : _now = now ?? DateTime.now;

  final String deviceId;
  final DateTime Function() _now;
  final _random = Random();

  final Map<String, LibraryRoot> _roots = {};
  final Map<String, Track> _tracks = {};
  final Map<String, String> _byRootPath = {}; // "$rootId\n$path" -> trackId
  final Map<String, String> _byDriveFileId = {}; // Drive fileId -> trackId
  final Map<String, int> _catalogTrackUpdatedAt = {};
  final Map<String, int> _rootCatalogUpdatedAt = {};
  final Map<String, String> _localAudioUrls = {}; // trackId -> blob: audio URL
  final Map<String, String> _localCoverUrls = {}; // trackId -> blob: cover URL
  final Map<String, String> _localLrcTexts = {}; // trackId -> sidecar .lrc text

  final Map<String, _FavRow> _favorites = {};
  final Map<String, _PlaylistRow> _playlists = {};
  final Map<String, _PlaylistItemRow> _items = {};
  final List<_HistoryRow> _history = [];
  final Set<String> _historyKeys = {};
  final Map<String, _PlayStateRow> _playStates = {};

  /// 曲目尚未加载进来时的待解析变更（加载 catalog 后重放）。
  final List<Map<String, dynamic>> _pending = [];

  /// 已看到的对端读取进度（peerDeviceId -> lastSeq）。
  final Map<String, int> peerCursors = {};

  /// 本机待发布的变更队列。
  final List<Map<String, dynamic>> _outbox = [];
  int _localSeq = 0;
  int _nextHistoryId = 1;
  int _clockFloor = 0;
  int _lastPlayStateLogAt = 0;

  int get trackCount => _tracks.length;
  int get localTrackCount => _localAudioUrls.length;
  int get cloudTrackCount => _tracks.length - _localAudioUrls.length;
  int get localSeq => _localSeq;
  bool get hasPendingPublish => _outbox.isNotEmpty;

  bool isLocalTrack(String trackId) => _localAudioUrls.containsKey(trackId);
  String? localAudioUrlOf(String trackId) => _localAudioUrls[trackId];
  String? localCoverUrlOf(String trackId) => _localCoverUrls[trackId];
  String? localLrcOf(String trackId) => _localLrcTexts[trackId];

  /// 按 Google Drive 文件 ID O(1) 反查对应曲目（供省流副本回退原文件用）。
  Track? trackByDriveFileId(String fileId) {
    final trackId = _byDriveFileId[fileId];
    return trackId == null ? null : _tracks[trackId];
  }

  /// 当前已关联的 Google Drive 音乐根目录（带 Drive folderId）。
  List<LibraryRoot> get driveRoots => [
        for (final r in _roots.values)
          if (r.kind == 'gdrive' &&
              r.enabled &&
              r.locator != null &&
              r.locator!.isNotEmpty)
            r,
      ]..sort((a, b) => a.id.compareTo(b.id));

  /// 当前所有云端曲目（不含浏览器本地临时导入的曲目）。
  List<Track> get cloudTracks => [
        for (final e in _tracks.entries)
          if (!_localAudioUrls.containsKey(e.key)) e.value,
      ];

  /// 某个根下已有的全部曲目。
  List<Track> tracksOfRoot(String rootId) => [
        for (final t in _tracks.values)
          if (t.rootId == rootId) t,
      ];

  /// 应用一次网页端对单个 Google Drive 音乐根目录的直接扫描结果（新增、更新、清理已删）。
  ({int added, int updated, int removed}) applyDriveRootScan({
    required String rootId,
    required List<Track> scannedTracks,
    required Set<String> presentPaths,
    required int scannedAtMs,
  }) {
    var added = 0;
    var updated = 0;
    var removed = 0;

    // 1. 清理 Drive 目录里已经不存在的旧曲目。
    final staleIds = <String>[];
    for (final t in _tracks.values) {
      if (t.rootId == rootId && !presentPaths.contains(t.path)) {
        staleIds.add(t.id);
      }
    }
    for (final id in staleIds) {
      final old = _tracks.remove(id);
      if (old != null) {
        final key = '${old.rootId}\n${old.path}';
        _byRootPath.remove(key);
        _catalogTrackUpdatedAt.remove(key);
        if (old.locator != null && _byDriveFileId[old.locator] == id) {
          _byDriveFileId.remove(old.locator);
        }
        removed++;
      }
    }

    // 2. 合入新增和有变更的曲目。
    for (final t in scannedTracks) {
      final key = '${t.rootId}\n${t.path}';
      final prevId = _byRootPath[key];
      final prevTrack = prevId != null ? _tracks[prevId] : _tracks[t.id];
      if (prevTrack == null) {
        added++;
      } else if (prevTrack.locator != t.locator ||
          prevTrack.size != t.size ||
          prevTrack.mtime != t.mtime ||
          prevTrack.title != t.title ||
          prevTrack.artist != t.artist ||
          prevTrack.album != t.album ||
          prevTrack.durationMs != t.durationMs) {
        updated++;
      }
      if (prevId != null && prevId != t.id) {
        final removedOld = _tracks.remove(prevId);
        if (removedOld?.locator != null &&
            _byDriveFileId[removedOld!.locator] == prevId) {
          _byDriveFileId.remove(removedOld.locator);
        }
      }
      _byRootPath[key] = t.id;
      if (t.locator != null && t.locator!.isNotEmpty) {
        _byDriveFileId[t.locator!] = t.id;
      }
      _tracks[t.id] = t;
      _catalogTrackUpdatedAt[key] = scannedAtMs;
    }

    final prevRootAt = _rootCatalogUpdatedAt[rootId] ?? -1;
    if (scannedAtMs >= prevRootAt) {
      _rootCatalogUpdatedAt[rootId] = scannedAtMs;
      final existingRoot = _roots[rootId];
      if (existingRoot != null && scannedAtMs > existingRoot.lastScanAt) {
        _roots[rootId] = LibraryRoot(
          id: existingRoot.id,
          path: existingRoot.path,
          enabled: existingRoot.enabled,
          addedAt: existingRoot.addedAt,
          trackCount: existingRoot.trackCount,
          kind: existingRoot.kind,
          accountId: existingRoot.accountId,
          displayName: existingRoot.displayName,
          locator: existingRoot.locator,
          priority: existingRoot.priority,
          syncEnabled: existingRoot.syncEnabled,
          state: existingRoot.state,
          lastScanAt: scannedAtMs,
        );
      }
    }
    _recomputeRootCounts();
    retryPending();
    return (added: added, updated: updated, removed: removed);
  }

  /// 导入一批浏览器本地音频文件（免登录直接播放，不进入云端同步投递箱）。
  /// 返回新增或更新的曲目 id 列表，以及因重复路径替换而被淘汰的旧 Blob URL 列表。
  ({List<String> trackIds, List<String> revokedUrls}) addLocalTracks(
    List<LocalBrowserTrackInput> items,
  ) {
    if (items.isEmpty) {
      return (trackIds: const [], revokedUrls: const []);
    }
    final now = _now().millisecondsSinceEpoch;
    _roots.putIfAbsent(
      browserLocalRootId,
      () => LibraryRoot(
        id: browserLocalRootId,
        path: yxTr('本机浏览器音乐'),
        enabled: true,
        addedAt: now,
        trackCount: 0,
        kind: 'browser_local',
        displayName: yxTr('本机音乐'),
        priority: 10,
        syncEnabled: false,
        state: 'ready',
      ),
    );

    final addedIds = <String>[];
    final revoked = <String>[];
    for (final item in items) {
      final path = item.relativePath.replaceAll('\\', '/').trim();
      if (path.isEmpty || item.audioUrl.isEmpty) continue;
      final rootPathKey = '$browserLocalRootId\n$path';
      final id = _byRootPath[rootPathKey] ?? _localTrackIdFor(path);
      final oldAudio = _localAudioUrls[id];
      if (oldAudio != null && oldAudio != item.audioUrl) {
        revoked.add(oldAudio);
      }
      final oldCover = _localCoverUrls[id];
      if (oldCover != null && oldCover != item.coverUrl) {
        revoked.add(oldCover);
      }
      _localAudioUrls[id] = item.audioUrl;
      if (item.coverUrl != null && item.coverUrl!.isNotEmpty) {
        _localCoverUrls[id] = item.coverUrl!;
      } else {
        _localCoverUrls.remove(id);
      }
      if (item.lrcText != null && item.lrcText!.trim().isNotEmpty) {
        _localLrcTexts[id] = item.lrcText!;
      } else {
        _localLrcTexts.remove(id);
      }

      final track = Track(
        id: id,
        rootId: browserLocalRootId,
        path: path,
        contentId: null,
        title: item.title.isEmpty ? path : item.title,
        artist: item.artist,
        album: item.album,
        albumArtist: item.artist,
        trackNo: item.trackNo,
        discNo: 0,
        year: 0,
        genre: '',
        durationMs: item.durationMs,
        bitrate: 0,
        sampleRate: 0,
        channels: 0,
        format: item.format.isEmpty ? null : item.format,
        size: item.size,
        mtime: item.mtime,
        coverId: item.coverUrl != null && item.coverUrl!.isNotEmpty ? id : null,
        sourceId: null,
        remoteId: null,
        addedAt: now,
        rev: 1,
        updatedAt: now,
        deletedAt: null,
      );
      _byRootPath[rootPathKey] = id;
      _tracks[id] = track;
      addedIds.add(id);
    }

    _recomputeRootCounts();
    return (trackIds: addedIds, revokedUrls: revoked);
  }

  /// 后台异步探测到本地音频真实时长后回填。
  bool updateLocalTrackDuration(String trackId, int durationMs) {
    if (durationMs <= 0 || !_localAudioUrls.containsKey(trackId)) return false;
    final t = _tracks[trackId];
    if (t == null || t.durationMs == durationMs) return false;
    _tracks[trackId] = Track(
      id: t.id,
      rootId: t.rootId,
      path: t.path,
      locator: t.locator,
      contentId: t.contentId,
      title: t.title,
      artist: t.artist,
      album: t.album,
      albumArtist: t.albumArtist,
      trackNo: t.trackNo,
      discNo: t.discNo,
      year: t.year,
      genre: t.genre,
      durationMs: durationMs,
      bitrate: t.bitrate,
      sampleRate: t.sampleRate,
      channels: t.channels,
      format: t.format,
      size: t.size,
      mtime: t.mtime,
      coverId: t.coverId,
      sourceId: t.sourceId,
      remoteId: t.remoteId,
      addedAt: t.addedAt,
      rev: t.rev,
      updatedAt: t.updatedAt,
      deletedAt: t.deletedAt,
    );
    return true;
  }

  /// 清空本次导入的所有浏览器本地曲目，返回需释放的 Blob URL 列表。
  List<String> clearLocalTracks() {
    final urls = <String>[
      ..._localAudioUrls.values,
      ..._localCoverUrls.values,
    ];
    final localIds = _localAudioUrls.keys.toSet();
    for (final id in localIds) {
      final t = _tracks.remove(id);
      if (t != null) {
        _byRootPath.remove('${t.rootId}\n${t.path}');
      }
      _favorites.remove(id);
      _playStates.remove(id);
    }
    _items.removeWhere(
        (_, row) => row.trackId != null && localIds.contains(row.trackId));
    _history
        .removeWhere((h) => h.trackId != null && localIds.contains(h.trackId));
    _localAudioUrls.clear();
    _localCoverUrls.clear();
    _localLrcTexts.clear();
    _roots.remove(browserLocalRootId);
    _recomputeRootCounts();
    return urls;
  }

  /// 退出 Google Drive 或切换同步库时清空云端数据，保留当前导入的本机浏览器曲目。
  void clearCloudData() {
    final cloudIds = [
      for (final e in _tracks.entries)
        if (!_localAudioUrls.containsKey(e.key)) e.key,
    ];
    for (final id in cloudIds) {
      final t = _tracks.remove(id);
      if (t != null) {
        final key = '${t.rootId}\n${t.path}';
        _byRootPath.remove(key);
        _catalogTrackUpdatedAt.remove(key);
      }
    }
    _roots.removeWhere((id, _) => id != browserLocalRootId);
    _byDriveFileId.clear();
    _rootCatalogUpdatedAt.clear();
    _favorites.removeWhere((id, _) => !_localAudioUrls.containsKey(id));
    _playlists.clear();
    _items.clear();
    _history.removeWhere(
        (h) => h.trackId == null || !_localAudioUrls.containsKey(h.trackId));
    _historyKeys.clear();
    _playStates.removeWhere((id, _) => !_localAudioUrls.containsKey(id));
    _pending.clear();
    peerCursors.clear();
    _outbox.clear();
    _localSeq = 0;
    _recomputeRootCounts();
  }

  static String _localTrackIdFor(String path) {
    // 稳定的 FNV-1a 64-bit（拆成两段 32-bit，兼容 dart2js / dart2wasm）。
    var h1 = 0x811c9dc5;
    var h2 = 0x01000193;
    for (var i = 0; i < path.length; i++) {
      final c = path.codeUnitAt(i);
      h1 ^= c;
      h1 = ((h1 * 0x01000193) & 0xffffffff);
      h2 ^= (c + i);
      h2 = ((h2 * 0x85ebca6b) & 0xffffffff);
    }
    return 'local:${h1.toRadixString(16).padLeft(8, '0')}'
        '${h2.toRadixString(16).padLeft(8, '0')}';
  }

  /// 启动时读回自己目录里已经发布过的最大 seq，避免刷新页面后重新从 1 开始写、
  /// 覆盖掉旧分段。
  void seedLocalSeq(int seq) {
    if (seq > _localSeq) _localSeq = seq;
  }

  /// 单调时钟（design.md §19.10.9）。
  int nextNowMs() {
    final sys = _now().millisecondsSinceEpoch;
    final t = sys > _clockFloor ? sys : _clockFloor + 1;
    _clockFloor = t;
    return t;
  }

  void _observeClock(int remoteMs) {
    final cap = _now().millisecondsSinceEpoch + 24 * 3600 * 1000;
    final clamped = remoteMs < cap ? remoteMs : cap;
    if (clamped > _clockFloor) _clockFloor = clamped;
  }

  /// 把不同设备为同一个 Google Drive 文件夹生成的独立 rootId 归并到同一主 rootId，
  /// 避免 PC 与手机各自发布 `catalog.yxs` 时曲库翻倍。
  String _canonicalRootIdFor(String incomingId, String? locator, String path) {
    if (_roots.containsKey(incomingId)) return incomingId;
    for (final existing in _roots.values) {
      if (existing.id == browserLocalRootId) continue;
      if (locator != null &&
          locator.isNotEmpty &&
          existing.locator == locator) {
        return existing.id;
      }
      if (path.isNotEmpty && existing.path == path) {
        return existing.id;
      }
    }
    return incomingId;
  }

  static Track _rebindTrack(
    Track t, {
    required String id,
    required String rootId,
  }) =>
      (t.id == id && t.rootId == rootId)
          ? t
          : Track(
              id: id,
              rootId: rootId,
              path: t.path,
              locator: t.locator,
              contentId: t.contentId,
              title: t.title,
              artist: t.artist,
              album: t.album,
              albumArtist: t.albumArtist,
              trackNo: t.trackNo,
              discNo: t.discNo,
              year: t.year,
              genre: t.genre,
              durationMs: t.durationMs,
              bitrate: t.bitrate,
              sampleRate: t.sampleRate,
              channels: t.channels,
              format: t.format,
              size: t.size,
              mtime: t.mtime,
              coverId: t.coverId,
              sourceId: t.sourceId,
              remoteId: t.remoteId,
              addedAt: t.addedAt,
              rev: t.rev,
              updatedAt: t.updatedAt,
              deletedAt: t.deletedAt,
            );

  /// 合入一份 `catalog.yxs` 的正文（§24.2）。按 Google Drive 文件夹（locator/path）归并
  /// 不同设备的 rootId，并按最新时间戳保留一份，避免多设备各自发布清单导致曲目翻倍或
  /// 过时清单复活已删曲目。
  void loadCatalog(Map<String, dynamic> body) {
    final catalogUpdatedAt = asInt(body['updatedAt']);
    final freshRoots = <String, int>{};
    final rootIdMap = <String, String>{};
    final rootScanAtMap = <String, int>{};
    final rawRoots = body['roots'];
    if (rawRoots is List) {
      for (final item in rawRoots) {
        if (item is! Map<String, dynamic>) continue;
        final id = asString(item['id']);
        if (id.isEmpty) continue;
        final path = asString(item['path']);
        final locator = asStringOrNull(item['locator']);
        final itemScanAt = asInt(item['lastScanAt']);
        final effectiveScanAt = itemScanAt > 0 ? itemScanAt : catalogUpdatedAt;
        final canonicalId = _canonicalRootIdFor(id, locator, path);
        rootIdMap[id] = canonicalId;
        rootScanAtMap[canonicalId] = effectiveScanAt;
        final prevRootAt = _rootCatalogUpdatedAt[canonicalId] ?? -1;
        if (effectiveScanAt < prevRootAt) continue;
        freshRoots[canonicalId] = effectiveScanAt;
        _roots[canonicalId] = LibraryRoot(
          id: canonicalId,
          path: path,
          enabled: true,
          addedAt: asInt(item['addedAt']),
          trackCount: 0,
          kind: asString(item['kind'], 'gdrive'),
          displayName: asStringOrNull(item['displayName']),
          locator: locator,
          priority: asInt(item['priority'], 30),
          syncEnabled: true,
          state: 'ready',
          lastScanAt: effectiveScanAt,
        );
      }
    }

    final incomingByRoot = <String, Set<String>>{};
    final rawTracks = body['tracks'];
    if (rawTracks is List) {
      for (final item in rawTracks) {
        if (item is! Map<String, dynamic>) continue;
        final rawTrack = Track.fromJson(item);
        if (rawTrack.id.isEmpty ||
            rawTrack.rootId.isEmpty ||
            rawTrack.path.isEmpty) {
          continue;
        }
        // 静态网页端只收录有 Drive fileId（locator）的曲目，确保能直接播。
        final fileId = rawTrack.locator;
        if (fileId == null || fileId.isEmpty) continue;
        final canonicalRootId = rootIdMap[rawTrack.rootId] ?? rawTrack.rootId;
        final effectiveScanAt =
            rootScanAtMap[canonicalRootId] ?? catalogUpdatedAt;
        final prevRootAt = _rootCatalogUpdatedAt[canonicalRootId] ?? -1;
        if (effectiveScanAt < prevRootAt) continue;
        final key = '$canonicalRootId\n${rawTrack.path}';
        final prevUpdated = _catalogTrackUpdatedAt[key] ?? -1;
        if (effectiveScanAt < prevUpdated) continue;

        // 同路径或同一 Drive fileId 复用已有曲目 id，既不翻倍又保持收藏/歌单引用稳定。
        final existingId = _byRootPath[key] ?? _byDriveFileId[fileId];
        final trackId = existingId ?? rawTrack.id;
        if (existingId != null) {
          final existingTrack = _tracks[existingId];
          if (existingTrack != null) {
            final oldKey = '${existingTrack.rootId}\n${existingTrack.path}';
            if (oldKey != key) {
              _byRootPath.remove(oldKey);
              _catalogTrackUpdatedAt.remove(oldKey);
            }
          }
        }
        final normalized = _rebindTrack(
          rawTrack,
          id: trackId,
          rootId: canonicalRootId,
        );
        _byRootPath[key] = trackId;
        _byDriveFileId[fileId] = trackId;
        _tracks[trackId] = normalized;
        _catalogTrackUpdatedAt[key] = effectiveScanAt;
        (incomingByRoot[canonicalRootId] ??= <String>{}).add(rawTrack.path);
      }
    }

    // 当收到同一根更新时间戳的完整 catalog 时，移除旧快照中已被删掉的曲目。
    for (final entry in freshRoots.entries) {
      final rootId = entry.key;
      final effectiveScanAt = entry.value;
      final prevRootAt = _rootCatalogUpdatedAt[rootId] ?? -1;
      if (effectiveScanAt > prevRootAt) {
        final keepPaths = incomingByRoot[rootId] ?? const <String>{};
        final stale = <String>[
          for (final t in _tracks.values)
            if (t.rootId == rootId && !keepPaths.contains(t.path)) t.id,
        ];
        for (final id in stale) {
          final old = _tracks.remove(id);
          if (old != null) {
            final key = '${old.rootId}\n${old.path}';
            _byRootPath.remove(key);
            _catalogTrackUpdatedAt.remove(key);
            if (old.locator != null && _byDriveFileId[old.locator] == id) {
              _byDriveFileId.remove(old.locator);
            }
          }
        }
        _rootCatalogUpdatedAt[rootId] = effectiveScanAt;
      }
    }

    _recomputeRootCounts();
    retryPending();
  }

  void _recomputeRootCounts() {
    final counts = <String, int>{};
    for (final t in _tracks.values) {
      counts[t.rootId] = (counts[t.rootId] ?? 0) + 1;
    }
    for (final id in _roots.keys.toList()) {
      final r = _roots[id]!;
      _roots[id] = LibraryRoot(
        id: r.id,
        path: r.path,
        enabled: r.enabled,
        addedAt: r.addedAt,
        trackCount: counts[id] ?? 0,
        kind: r.kind,
        accountId: r.accountId,
        displayName: r.displayName,
        locator: r.locator,
        priority: r.priority,
        syncEnabled: r.syncEnabled,
        state: r.state,
        lastScanAt: r.lastScanAt,
      );
    }
  }

  /// 应用一批来自投递箱的变更（和 C++ `sync::applyChanges` 同语义）。
  void applyChanges(List<Map<String, dynamic>> changes) {
    for (final c in changes) {
      final entity = asString(c['entity']);
      final entityId = asString(c['entityId']);
      final op = asString(c['op']);
      final rev = asInt(c['rev']);
      final updatedAt = asInt(c['updatedAt']);
      final dev = asString(c['deviceId']);
      final payload = c['payload'] is Map<String, dynamic>
          ? c['payload'] as Map<String, dynamic>
          : null;
      _observeClock(updatedAt);

      switch (entity) {
        case 'playlists':
          _applyPlaylist(entityId, op, rev, updatedAt, dev, payload);
        case 'playlist_items':
          _applyPlaylistItem(entityId, op, rev, updatedAt, dev, payload, c);
        case 'favorites':
          _applyFavorite(op, rev, updatedAt, dev, payload, c);
        case 'history':
          _applyHistory(updatedAt, dev, payload);
        case 'playstate':
          _applyPlayState(updatedAt, dev, payload, c);
        case 'roots':
          // 根元数据仅补充展示名，真正的曲目与 fileId 来自 catalog.yxs。
          break;
      }
    }
  }

  void retryPending() {
    if (_pending.isEmpty) return;
    final batch = List<Map<String, dynamic>>.of(_pending);
    _pending.clear();
    applyChanges(batch);
    // 也尝试把歌单里 trackId 为空的占位项按 trackRef 补齐。
    for (final item in _items.values) {
      if (item.trackId == null && item.trackRef != null) {
        item.trackId = resolveTrackRef(item.trackRef!);
      }
    }
    for (final h in _history) {
      if (h.trackId == null && h.trackRef != null) {
        h.trackId = resolveTrackRef(h.trackRef!);
      }
    }
  }

  /// 取出并清空当前待发布的变更，供上层打包成 `seg-*.yxs`。
  ({int from, int to, List<Map<String, dynamic>> changes}) drainOutbox() {
    if (_outbox.isEmpty) return (from: 0, to: 0, changes: const []);
    final items = List<Map<String, dynamic>>.of(_outbox);
    _outbox.clear();
    return (
      from: asInt(items.first['seq']),
      to: asInt(items.last['seq']),
      changes: items,
    );
  }

  /// 发布失败时把变更放回队列头部，下一轮重推。
  void restoreOutbox(List<Map<String, dynamic>> changes) {
    if (changes.isEmpty) return;
    _outbox.insertAll(0, changes);
  }

  /// 找出一首歌的 Google Drive fileId（本机浏览器导入曲目返回 null）。
  String? fileIdOf(String trackId) =>
      _localAudioUrls.containsKey(trackId) ? null : _tracks[trackId]?.locator;

  /// 找出一首歌的音频格式（如 `flac` / `mp3`），给音频代理补标准 MIME 类型。
  String? formatOf(String trackId) => _tracks[trackId]?.format;

  /// 找出一首歌的文件总字节数，给 Service Worker 在 CORS 隐藏 Content-Range 时补齐 206 头。
  int sizeOf(String trackId) => _tracks[trackId]?.size ?? 0;

  /// 找出一首歌所属根的 Drive folderId 与相对路径（找同目录 `.lrc` 用）。
  ({String rootFolderId, String relativePath})? driveLocationOf(
      String trackId) {
    if (_localAudioUrls.containsKey(trackId)) return null;
    final t = _tracks[trackId];
    if (t == null) return null;
    final root = _roots[t.rootId];
    final folderId = root?.locator;
    if (folderId == null || folderId.isEmpty) return null;
    return (rootFolderId: folderId, relativePath: t.path);
  }

  // —— 查询接口（对齐 CoreMethods 返回形状）——

  Map<String, dynamic> listRoots() => {
        'items': [
          for (final r in _roots.values)
            {
              'id': r.id,
              'path': r.path,
              'enabled': r.enabled,
              'addedAt': r.addedAt,
              'count': r.trackCount,
              'kind': r.kind,
              'displayName': r.displayName,
              'locator': r.locator,
              'priority': r.priority,
              'syncEnabled': r.syncEnabled,
              'state': r.state,
            },
        ],
      };

  Map<String, dynamic> stats({String? rootId}) {
    final list = rootId == null
        ? _tracks.values
        : _tracks.values.where((t) => t.rootId == rootId);
    final albums = <String>{};
    final artists = <String>{};
    var durationMs = 0;
    var totalSize = 0;
    var count = 0;
    for (final t in list) {
      count++;
      durationMs += t.durationMs;
      totalSize += t.size;
      if (t.album.isNotEmpty) {
        albums.add(
            '${t.albumArtist.isNotEmpty ? t.albumArtist : t.artist}\n${t.album}');
      }
      if (t.artist.isNotEmpty) artists.add(t.artist);
    }
    return {
      'tracks': count,
      'albums': albums.length,
      'artists': artists.length,
      'durationMs': durationMs,
      'totalSize': totalSize,
    };
  }

  Map<String, dynamic> queryTracks(Map<String, dynamic> args) {
    final filter = args['filter'] is Map<String, dynamic>
        ? args['filter'] as Map<String, dynamic>
        : const <String, dynamic>{};
    final sort = args['sort'] is Map<String, dynamic>
        ? args['sort'] as Map<String, dynamic>
        : const <String, dynamic>{};
    final offset = asInt(args['offset']);
    final limit = asInt(args['limit'], 200);

    final rootId = asStringOrNull(filter['rootId']);
    final sourceKind = asStringOrNull(filter['sourceKind']);
    final search = asStringOrNull(filter['search'])?.trim();
    final hasAlbum = filter.containsKey('album') && filter['album'] != null;
    final album = asString(filter['album']);
    final hasAlbumArtist =
        filter.containsKey('albumArtist') && filter['albumArtist'] != null;
    final albumArtist = asString(filter['albumArtist']);
    final hasArtist = filter.containsKey('artist') && filter['artist'] != null;
    final artist = asString(filter['artist']);

    final matched = <Track>[];
    for (final t in _tracks.values) {
      if (rootId != null && t.rootId != rootId) continue;
      if (sourceKind != null && _roots[t.rootId]?.kind != sourceKind) continue;
      if (hasAlbum && t.album != album) continue;
      if (hasAlbumArtist && t.albumArtist != albumArtist) continue;
      if (hasArtist && t.artist != artist) continue;
      if (search != null && search.isNotEmpty) {
        if (!matchesSearchFields([t.title, t.artist, t.album], search)) {
          continue;
        }
      }
      matched.add(t);
    }

    final field = asString(sort['field'], 'addedAt');
    final desc = asBool(sort['desc']);
    if (field == 'random') {
      final seed = asInt(sort['seed']);
      final keys = <String, int>{
        for (final t in matched) t.id: dailyShuffleKey(seed, t.id),
      };
      matched.sort((a, b) {
        final cmp = keys[a.id]!.compareTo(keys[b.id]!);
        if (cmp != 0) return desc ? -cmp : cmp;
        return a.id.compareTo(b.id);
      });
    } else {
      matched.sort((a, b) {
        final cmp = switch (field) {
          'title' => a.title.toLowerCase().compareTo(b.title.toLowerCase()),
          'artist' => a.artist.toLowerCase().compareTo(b.artist.toLowerCase()),
          'album' => a.album.toLowerCase().compareTo(b.album.toLowerCase()),
          'durationMs' => a.durationMs.compareTo(b.durationMs),
          _ => a.addedAt.compareTo(b.addedAt),
        };
        if (cmp != 0) return desc ? -cmp : cmp;
        return a.id.compareTo(b.id);
      });
    }

    final page = _slice(matched, offset, limit);
    return {
      'items': [for (final t in page) _trackToJson(t)],
      'total': matched.length,
    };
  }

  Map<String, dynamic> getTrack(String id) {
    final t = _tracks[id];
    if (t == null) {
      throw CoreException(
          CoreErrorCodes.notFound, yxTr('曲目不存在：{id}', {'id': id}));
    }
    return {'track': _trackToJson(t)};
  }

  Map<String, dynamic> getTracksMany(List<String> ids) {
    final seen = <String>{};
    final out = <Map<String, dynamic>>[];
    for (final id in ids) {
      if (!seen.add(id)) continue;
      final t = _tracks[id];
      if (t != null) out.add(_trackToJson(t));
    }
    return {'items': out};
  }

  Map<String, dynamic> alternates(String id) {
    final t = _tracks[id];
    return {
      'items': t == null ? const [] : [_trackToJson(t)]
    };
  }

  Map<String, dynamic> queryAlbums(Map<String, dynamic> args) {
    final filter = args['filter'] is Map<String, dynamic>
        ? args['filter'] as Map<String, dynamic>
        : const <String, dynamic>{};
    final search = asStringOrNull(filter['search'])?.trim();
    final offset = asInt(args['offset']);
    final limit = asInt(args['limit'], 200);

    final groups = <String, List<Track>>{};
    for (final t in _tracks.values) {
      final key = '${t.albumArtist}\n${t.album}';
      groups.putIfAbsent(key, () => []).add(t);
    }

    final albums = <Map<String, dynamic>>[];
    for (final list in groups.values) {
      final first = list.first;
      if (search != null && search.isNotEmpty) {
        if (!matchesSearchFields([first.album, first.albumArtist], search)) {
          continue;
        }
      }
      int? minYear;
      var durationMs = 0;
      String? coverId;
      for (final t in list) {
        durationMs += t.durationMs;
        if (t.year != null && (minYear == null || t.year! < minYear)) {
          minYear = t.year;
        }
        coverId ??= t.coverId;
      }
      albums.add({
        'album': first.album,
        'albumArtist': first.albumArtist,
        'trackCount': list.length,
        'durationMs': durationMs,
        'year': minYear,
        'coverId': coverId,
      });
    }
    albums.sort((a, b) {
      final byAlbum = (a['album'] as String)
          .toLowerCase()
          .compareTo((b['album'] as String).toLowerCase());
      if (byAlbum != 0) return byAlbum;
      return (a['albumArtist'] as String)
          .toLowerCase()
          .compareTo((b['albumArtist'] as String).toLowerCase());
    });
    return {
      'items': _slice(albums, offset, limit),
      'total': albums.length,
    };
  }

  Map<String, dynamic> queryArtists(Map<String, dynamic> args) {
    final filter = args['filter'] is Map<String, dynamic>
        ? args['filter'] as Map<String, dynamic>
        : const <String, dynamic>{};
    final search = asStringOrNull(filter['search'])?.trim();
    final offset = asInt(args['offset']);
    final limit = asInt(args['limit'], 200);

    final groups = <String, List<Track>>{};
    for (final t in _tracks.values) {
      groups.putIfAbsent(t.artist, () => []).add(t);
    }
    final artists = <Map<String, dynamic>>[];
    for (final entry in groups.entries) {
      if (search != null &&
          search.isNotEmpty &&
          !matchesSearchFields([entry.key], search)) {
        continue;
      }
      final albums = <String>{};
      var durationMs = 0;
      for (final t in entry.value) {
        durationMs += t.durationMs;
        if (t.album.isNotEmpty) albums.add(t.album);
      }
      artists.add({
        'artist': entry.key,
        'trackCount': entry.value.length,
        'albumCount': albums.length,
        'durationMs': durationMs,
      });
    }
    artists.sort((a, b) => (a['artist'] as String)
        .toLowerCase()
        .compareTo((b['artist'] as String).toLowerCase()));
    return {
      'items': _slice(artists, offset, limit),
      'total': artists.length,
    };
  }

  // —— 收藏 ——

  Map<String, dynamic> listFavorites({int offset = 0, int limit = 200}) {
    final live = [
      for (final f in _favorites.values)
        if (f.deletedAt == null && _tracks.containsKey(f.trackId)) f,
    ]..sort((a, b) => b.addedAt.compareTo(a.addedAt));
    return {
      'items': [
        for (final f in _slice(live, offset, limit))
          {
            'trackId': f.trackId,
            'trackRef': f.trackRef,
            'addedAt': f.addedAt,
            'rev': f.rev,
            'updatedAt': f.updatedAt,
            'deviceId': f.deviceId,
          },
      ],
      'total': live.length,
    };
  }

  Map<String, dynamic> setFavorite(String trackId, bool value) {
    final track = _tracks[trackId];
    if (track == null) {
      throw CoreException(
          CoreErrorCodes.notFound, yxTr('曲目不存在：{id}', {'id': trackId}));
    }
    final now = nextNowMs();
    final ref = _trackRefOf(track);
    final hint = _trackHintOf(track);
    final existing = _favorites[trackId];
    final rev = (existing?.rev ?? 0) + 1;
    final isLocal = _localAudioUrls.containsKey(trackId);
    if (value) {
      _favorites[trackId] = _FavRow(
        trackId: trackId,
        trackRef: ref,
        addedAt: existing?.deletedAt == null ? (existing?.addedAt ?? now) : now,
        rev: rev,
        updatedAt: now,
        deviceId: deviceId,
        deletedAt: null,
      );
      if (!isLocal) {
        _appendOutbox(
          entity: 'favorites',
          entityId: trackId,
          op: 'upsert',
          rev: rev,
          updatedAt: now,
          payload: {
            'trackRef': ref,
            'addedAt': _favorites[trackId]!.addedAt,
            'track': hint,
          },
        );
      }
    } else {
      _favorites[trackId] = _FavRow(
        trackId: trackId,
        trackRef: ref,
        addedAt: existing?.addedAt ?? now,
        rev: rev,
        updatedAt: now,
        deviceId: deviceId,
        deletedAt: now,
      );
      if (!isLocal) {
        _appendOutbox(
          entity: 'favorites',
          entityId: trackId,
          op: 'delete',
          rev: rev,
          updatedAt: now,
          payload: {'trackRef': ref, 'track': hint},
        );
      }
    }
    return {'value': value};
  }

  // —— 歌单 ——

  Map<String, dynamic> listPlaylists() {
    final live = [
      for (final p in _playlists.values)
        if (p.deletedAt == null) p,
    ]..sort((a, b) => a.sortKey.compareTo(b.sortKey));
    return {
      'items': [for (final p in live) _playlistToJson(p)],
    };
  }

  Map<String, dynamic> createPlaylist(String name, {bool localOnly = false}) {
    final trimmed = name.trim();
    if (trimmed.isEmpty) {
      throw CoreException(CoreErrorCodes.invalidArg, yxTr('歌单名不能为空'));
    }
    final live = [
      for (final p in _playlists.values)
        if (p.deletedAt == null) p,
    ]..sort((a, b) => a.sortKey.compareTo(b.sortKey));
    final sortKey = _keyBetween(live.isEmpty ? null : live.last.sortKey, null);
    final now = nextNowMs();
    final id = _newId();
    final row = _PlaylistRow(
      id: id,
      name: trimmed,
      sortKey: sortKey,
      createdAt: now,
      rev: 1,
      updatedAt: now,
      deviceId: deviceId,
      localOnly: localOnly,
    );
    _playlists[id] = row;
    if (!localOnly) {
      _appendOutbox(
        entity: 'playlists',
        entityId: id,
        op: 'upsert',
        rev: row.rev,
        updatedAt: now,
        payload: {
          'name': row.name,
          'sortKey': row.sortKey,
          'createdAt': row.createdAt,
        },
      );
    }
    return {'id': id};
  }

  Map<String, dynamic> renamePlaylist(String id, String name) {
    final p = _requirePlaylist(id);
    final trimmed = name.trim();
    if (trimmed.isEmpty) {
      throw CoreException(CoreErrorCodes.invalidArg, yxTr('歌单名不能为空'));
    }
    final now = nextNowMs();
    p.name = trimmed;
    p.rev++;
    p.updatedAt = now;
    p.deviceId = deviceId;
    if (!p.localOnly) {
      _appendOutbox(
        entity: 'playlists',
        entityId: p.id,
        op: 'upsert',
        rev: p.rev,
        updatedAt: now,
        payload: {
          'name': p.name,
          'sortKey': p.sortKey,
          'createdAt': p.createdAt,
        },
      );
    }
    return {'ok': true};
  }

  Map<String, dynamic> deletePlaylist(String id) {
    final p = _requirePlaylist(id);
    final now = nextNowMs();
    p.deletedAt = now;
    p.rev++;
    p.updatedAt = now;
    p.deviceId = deviceId;
    if (!p.localOnly) {
      _appendOutbox(
        entity: 'playlists',
        entityId: p.id,
        op: 'delete',
        rev: p.rev,
        updatedAt: now,
        payload: {'name': p.name},
      );
    }
    return {'ok': true};
  }

  Map<String, dynamic> setPlaylistLocalOnly(String id, bool localOnly) {
    final p = _requirePlaylist(id);
    if (p.localOnly == localOnly) return {'id': p.id};
    final now = nextNowMs();
    if (localOnly) {
      // 同步 → 仅本机：发 detach（§19.11）。
      p.localOnly = true;
      p.rev++;
      p.updatedAt = now;
      p.deviceId = deviceId;
      _appendOutbox(
        entity: 'playlists',
        entityId: p.id,
        op: 'detach',
        rev: p.rev,
        updatedAt: now,
        payload: {'id': p.id},
      );
      return {'id': p.id};
    }

    // 仅本机 → 同步：换新 UUID 整份发布。
    final newId = _newId();
    final created = _PlaylistRow(
      id: newId,
      name: p.name,
      sortKey: p.sortKey,
      createdAt: p.createdAt,
      rev: 1,
      updatedAt: now,
      deviceId: deviceId,
      localOnly: false,
    );
    _playlists[newId] = created;
    _appendOutbox(
      entity: 'playlists',
      entityId: newId,
      op: 'upsert',
      rev: 1,
      updatedAt: now,
      payload: {
        'name': created.name,
        'sortKey': created.sortKey,
        'createdAt': created.createdAt,
      },
    );
    final oldItems = _liveItemsOf(p.id);
    for (final old in oldItems) {
      final newItemId = _newId();
      final t = old.trackId == null ? null : _tracks[old.trackId!];
      final ref = t != null ? _trackRefOf(t) : old.trackRef;
      final copy = _PlaylistItemRow(
        id: newItemId,
        playlistId: newId,
        trackId: old.trackId,
        trackRef: ref,
        sortKey: old.sortKey,
        addedAt: old.addedAt,
        rev: 1,
        updatedAt: now,
        deviceId: deviceId,
      );
      _items[newItemId] = copy;
      _appendOutbox(
        entity: 'playlist_items',
        entityId: newItemId,
        op: 'upsert',
        rev: 1,
        updatedAt: now,
        payload: {
          'playlistId': newId,
          'sortKey': copy.sortKey,
          'addedAt': copy.addedAt,
          if (ref != null) 'trackRef': ref,
          if (t != null) 'track': _trackHintOf(t),
        },
      );
      _items.remove(old.id);
    }
    _playlists.remove(p.id);
    return {'id': newId};
  }

  Map<String, dynamic> listPlaylistItems(String playlistId) {
    _requirePlaylist(playlistId);
    final list = _liveItemsOf(playlistId);
    return {
      'items': [
        for (final it in list)
          {
            'id': it.id,
            'playlistId': it.playlistId,
            'trackId': it.trackId,
            'trackRef': it.trackRef,
            'sortKey': it.sortKey,
            'addedAt': it.addedAt,
            'rev': it.rev,
            'updatedAt': it.updatedAt,
            'deviceId': it.deviceId,
            'deletedAt': it.deletedAt,
          },
      ],
    };
  }

  Map<String, dynamic> addPlaylistItems(
    String playlistId,
    List<String> trackIds, {
    String? afterItemId,
  }) {
    final p = _requirePlaylist(playlistId);
    final live = _liveItemsOf(playlistId);
    String? prevKey;
    String? nextKey;
    if (afterItemId != null) {
      final idx = live.indexWhere((i) => i.id == afterItemId);
      if (idx >= 0) {
        prevKey = live[idx].sortKey;
        if (idx + 1 < live.length) nextKey = live[idx + 1].sortKey;
      } else {
        prevKey = live.isEmpty ? null : live.last.sortKey;
      }
    } else {
      prevKey = live.isEmpty ? null : live.last.sortKey;
    }

    final createdIds = <String>[];
    for (final tid in trackIds) {
      final t = _tracks[tid];
      if (t == null) continue;
      final now = nextNowMs();
      final sortKey = _keyBetween(prevKey, nextKey);
      prevKey = sortKey;
      final id = _newId();
      final ref = _trackRefOf(t);
      final row = _PlaylistItemRow(
        id: id,
        playlistId: playlistId,
        trackId: tid,
        trackRef: ref,
        sortKey: sortKey,
        addedAt: now,
        rev: 1,
        updatedAt: now,
        deviceId: deviceId,
      );
      _items[id] = row;
      createdIds.add(id);
      if (!p.localOnly && !_localAudioUrls.containsKey(tid)) {
        _appendOutbox(
          entity: 'playlist_items',
          entityId: id,
          op: 'upsert',
          rev: 1,
          updatedAt: now,
          payload: {
            'playlistId': playlistId,
            'sortKey': sortKey,
            'addedAt': now,
            'trackRef': ref,
            'track': _trackHintOf(t),
          },
        );
      }
    }
    return {'itemIds': createdIds};
  }

  Map<String, dynamic> removePlaylistItems(
      String playlistId, List<String> itemIds) {
    final p = _requirePlaylist(playlistId);
    var removed = 0;
    for (final id in itemIds) {
      final row = _items[id];
      if (row == null ||
          row.playlistId != playlistId ||
          row.deletedAt != null) {
        continue;
      }
      final now = nextNowMs();
      row.deletedAt = now;
      row.rev++;
      row.updatedAt = now;
      row.deviceId = deviceId;
      removed++;
      if (!p.localOnly) {
        _appendOutbox(
          entity: 'playlist_items',
          entityId: row.id,
          op: 'delete',
          rev: row.rev,
          updatedAt: now,
          payload: {'playlistId': playlistId},
        );
      }
    }
    return {'removed': removed};
  }

  Map<String, dynamic> movePlaylistItem(
    String playlistId,
    String itemId, {
    String? beforeItemId,
    String? afterItemId,
  }) {
    final p = _requirePlaylist(playlistId);
    final row = _items[itemId];
    if (row == null || row.playlistId != playlistId || row.deletedAt != null) {
      throw CoreException(
          CoreErrorCodes.notFound, yxTr('歌单项不存在：{id}', {'id': itemId}));
    }
    final others = [
      for (final i in _liveItemsOf(playlistId))
        if (i.id != itemId) i,
    ];
    String? prevKey;
    String? nextKey;
    if (beforeItemId != null) {
      final idx = others.indexWhere((i) => i.id == beforeItemId);
      if (idx >= 0) {
        nextKey = others[idx].sortKey;
        if (idx > 0) prevKey = others[idx - 1].sortKey;
      }
    } else if (afterItemId != null) {
      final idx = others.indexWhere((i) => i.id == afterItemId);
      if (idx >= 0) {
        prevKey = others[idx].sortKey;
        if (idx + 1 < others.length) nextKey = others[idx + 1].sortKey;
      }
    } else {
      prevKey = others.isEmpty ? null : others.last.sortKey;
    }

    final newKey = _keyBetween(prevKey, nextKey);
    final now = nextNowMs();
    row.sortKey = newKey;
    row.rev++;
    row.updatedAt = now;
    row.deviceId = deviceId;
    if (!p.localOnly) {
      final t = row.trackId == null ? null : _tracks[row.trackId!];
      _appendOutbox(
        entity: 'playlist_items',
        entityId: row.id,
        op: 'upsert',
        rev: row.rev,
        updatedAt: now,
        payload: {
          'playlistId': playlistId,
          'sortKey': newKey,
          'addedAt': row.addedAt,
          if (row.trackRef != null) 'trackRef': row.trackRef,
          if (t != null) 'track': _trackHintOf(t),
        },
      );
    }
    return {'sortKey': newKey};
  }

  // —— 历史与播放进度 ——

  Map<String, dynamic> recordHistory(String trackId,
      {int? playedAt, int positionMs = 0}) {
    final t = _tracks[trackId];
    if (t == null) {
      throw CoreException(
          CoreErrorCodes.notFound, yxTr('曲目不存在：{id}', {'id': trackId}));
    }
    final ts = playedAt ?? _now().millisecondsSinceEpoch;
    final ref = _trackRefOf(t);
    final id = _nextHistoryId++;
    final row = _HistoryRow(
      id: id,
      trackId: trackId,
      trackRef: ref,
      playedAt: ts,
      positionMs: positionMs,
      deviceId: deviceId,
    );
    _history.add(row);
    _historyKeys.add('$deviceId\n$ts\n$ref');
    if (!_localAudioUrls.containsKey(trackId)) {
      _appendOutbox(
        entity: 'history',
        entityId: 'h-$id',
        op: 'upsert',
        rev: ts,
        updatedAt: ts,
        payload: {
          'trackRef': ref,
          'playedAt': ts,
          'positionMs': positionMs,
          'track': _trackHintOf(t),
        },
      );
    }
    return {'id': id};
  }

  Map<String, dynamic> listHistory({int offset = 0, int limit = 200}) {
    final sorted = [..._history]
      ..sort((a, b) => b.playedAt.compareTo(a.playedAt));
    return {
      'items': [
        for (final h in _slice(sorted, offset, limit))
          {
            'id': h.id,
            'trackId': h.trackId,
            'trackRef': h.trackRef,
            'playedAt': h.playedAt,
            'positionMs': h.positionMs,
            'deviceId': h.deviceId,
          },
      ],
    };
  }

  Map<String, dynamic> clearHistory({int? before}) {
    final beforeCount = _history.length;
    if (before == null) {
      _history.clear();
      _historyKeys.clear();
    } else {
      _history.removeWhere((h) => h.playedAt < before);
    }
    return {'removed': beforeCount - _history.length};
  }

  Map<String, dynamic> getPlayState(String trackId) {
    final s = _playStates[trackId];
    return {
      'trackId': trackId,
      'positionMs': s?.positionMs ?? 0,
      'updatedAt': s?.updatedAt ?? 0,
      'deviceId': s?.deviceId ?? '',
    };
  }

  Map<String, dynamic> setPlayState(String trackId, int positionMs) {
    final t = _tracks[trackId];
    if (t == null) {
      throw CoreException(
          CoreErrorCodes.notFound, yxTr('曲目不存在：{id}', {'id': trackId}));
    }
    final now = nextNowMs();
    _playStates[trackId] = _PlayStateRow(
      trackId: trackId,
      positionMs: positionMs,
      updatedAt: now,
      deviceId: deviceId,
    );
    // 同步日志 30s 节流（§6.7 补遗）；浏览器本地临时曲目不进同步投递箱。
    if (!_localAudioUrls.containsKey(trackId) &&
        now - _lastPlayStateLogAt >= 30000) {
      _lastPlayStateLogAt = now;
      final ref = _trackRefOf(t);
      _appendOutbox(
        entity: 'playstate',
        entityId: ref,
        op: 'upsert',
        rev: now,
        updatedAt: now,
        payload: {
          'trackRef': ref,
          'positionMs': positionMs,
          'track': _trackHintOf(t),
        },
      );
    }
    return {'ok': true};
  }

  // —— 入站变更合并（对齐 core/src/sync/apply.cpp）——

  void _applyPlaylist(
    String id,
    String op,
    int rev,
    int updatedAt,
    String dev,
    Map<String, dynamic>? payload,
  ) {
    if (id.isEmpty) return;
    final existing = _playlists[id];
    if (existing != null && existing.localOnly) return; // 一旦解除，永不再合
    if (op == 'detach') {
      if (existing != null) {
        existing.localOnly = true;
        existing.rev = rev;
        existing.updatedAt = updatedAt;
        existing.deviceId = dev;
      }
      return;
    }
    if (existing != null &&
        !_remoteWins(updatedAt, dev, existing.updatedAt, existing.deviceId)) {
      return;
    }
    if (op == 'delete') {
      _playlists[id] = _PlaylistRow(
        id: id,
        name: asString(payload?['name'], existing?.name ?? ''),
        sortKey: existing?.sortKey ?? 'a',
        createdAt: existing?.createdAt ?? updatedAt,
        rev: rev,
        updatedAt: updatedAt,
        deviceId: dev,
        deletedAt: updatedAt,
      );
      return;
    }
    if (op == 'upsert' && payload != null) {
      final name = asString(payload['name']);
      final sortKey = asString(payload['sortKey']);
      if (name.isEmpty || sortKey.isEmpty) return;
      _playlists[id] = _PlaylistRow(
        id: id,
        name: name,
        sortKey: sortKey,
        createdAt: asInt(payload['createdAt'], updatedAt),
        rev: rev,
        updatedAt: updatedAt,
        deviceId: dev,
        deletedAt: null,
      );
    }
  }

  void _applyPlaylistItem(
    String id,
    String op,
    int rev,
    int updatedAt,
    String dev,
    Map<String, dynamic>? payload,
    Map<String, dynamic> rawChange,
  ) {
    if (id.isEmpty) return;
    final playlistId =
        asString(payload?['playlistId'], _items[id]?.playlistId ?? '');
    final pl = _playlists[playlistId];
    if (pl != null && pl.localOnly) return;
    final existing = _items[id];
    if (existing != null &&
        !_remoteWins(updatedAt, dev, existing.updatedAt, existing.deviceId)) {
      return;
    }
    if (op == 'delete') {
      if (existing != null) {
        existing.deletedAt = updatedAt;
        existing.rev = rev;
        existing.updatedAt = updatedAt;
        existing.deviceId = dev;
      }
      return;
    }
    if (op == 'upsert' && payload != null) {
      if (playlistId.isEmpty) return;
      final sortKey = asString(payload['sortKey']);
      if (sortKey.isEmpty) return;
      final ref = asStringOrNull(payload['trackRef']);
      final hint = payload['track'] is Map<String, dynamic>
          ? payload['track'] as Map<String, dynamic>
          : null;
      final trackId = _resolveHintOrRef(hint, ref);
      if (trackId == null && hint != null) {
        _pending.add(rawChange);
      }
      _items[id] = _PlaylistItemRow(
        id: id,
        playlistId: playlistId,
        trackId: trackId,
        trackRef: ref,
        sortKey: sortKey,
        addedAt: asInt(payload['addedAt'], updatedAt),
        rev: rev,
        updatedAt: updatedAt,
        deviceId: dev,
        deletedAt: null,
      );
    }
  }

  void _applyFavorite(
    String op,
    int rev,
    int updatedAt,
    String dev,
    Map<String, dynamic>? payload,
    Map<String, dynamic> rawChange,
  ) {
    if (payload == null) return;
    final ref = asStringOrNull(payload['trackRef']);
    final hint = payload['track'] is Map<String, dynamic>
        ? payload['track'] as Map<String, dynamic>
        : null;
    final trackId = _resolveHintOrRef(hint, ref);
    if (trackId == null) {
      if (hint != null) _pending.add(rawChange);
      return;
    }
    final existing = _favorites[trackId];
    if (existing != null &&
        !_remoteWins(updatedAt, dev, existing.updatedAt, existing.deviceId)) {
      return;
    }
    _favorites[trackId] = _FavRow(
      trackId: trackId,
      trackRef: ref ?? existing?.trackRef,
      addedAt: asInt(payload['addedAt'], existing?.addedAt ?? updatedAt),
      rev: rev,
      updatedAt: updatedAt,
      deviceId: dev,
      deletedAt: op == 'delete' ? updatedAt : null,
    );
  }

  void _applyHistory(int updatedAt, String dev, Map<String, dynamic>? payload) {
    if (payload == null) return;
    final playedAt = asInt(payload['playedAt'], updatedAt);
    final ref = asStringOrNull(payload['trackRef']);
    final hint = payload['track'] is Map<String, dynamic>
        ? payload['track'] as Map<String, dynamic>
        : null;
    final trackId = _resolveHintOrRef(hint, ref);
    final key = '$dev\n$playedAt\n${ref ?? trackId ?? ''}';
    if (!_historyKeys.add(key)) return;
    _history.add(_HistoryRow(
      id: _nextHistoryId++,
      trackId: trackId,
      trackRef: ref,
      playedAt: playedAt,
      positionMs: asInt(payload['positionMs']),
      deviceId: dev,
    ));
  }

  void _applyPlayState(
    int updatedAt,
    String dev,
    Map<String, dynamic>? payload,
    Map<String, dynamic> rawChange,
  ) {
    if (payload == null) return;
    final ref = asStringOrNull(payload['trackRef']);
    final hint = payload['track'] is Map<String, dynamic>
        ? payload['track'] as Map<String, dynamic>
        : null;
    final trackId = _resolveHintOrRef(hint, ref);
    if (trackId == null) {
      if (hint != null) _pending.add(rawChange);
      return;
    }
    final existing = _playStates[trackId];
    if (existing != null &&
        !_remoteWins(updatedAt, dev, existing.updatedAt, existing.deviceId)) {
      return;
    }
    _playStates[trackId] = _PlayStateRow(
      trackId: trackId,
      positionMs: asInt(payload['positionMs']),
      updatedAt: updatedAt,
      deviceId: dev,
    );
  }

  // —— 曲目跨设备身份匹配（对齐 core/src/db/track_identity.cpp）——

  String? _resolveHintOrRef(Map<String, dynamic>? hint, String? ref) {
    if (hint != null) {
      final byHint = _resolveHint(hint);
      if (byHint != null) return byHint;
    }
    if (ref != null && ref.isNotEmpty) {
      return resolveTrackRef(ref);
    }
    return null;
  }

  String? _resolveHint(Map<String, dynamic> hint) {
    // 0. 远程根精确位置 (rootId, path)
    final rootId = asStringOrNull(hint['rootId']);
    final path = asStringOrNull(hint['path']);
    if (rootId != null &&
        rootId.isNotEmpty &&
        path != null &&
        path.isNotEmpty) {
      final hit = _byRootPath['$rootId\n$path'];
      if (hit != null) return hit;
    }
    // 1. contentId
    final cid = asStringOrNull(hint['contentId']);
    if (cid != null && cid.isNotEmpty) {
      for (final t in _tracks.values) {
        if (t.contentId == cid) return t.id;
      }
    }
    // 2. sourceId + remoteId
    final src = asStringOrNull(hint['sourceId']);
    final rem = asStringOrNull(hint['remoteId']);
    if (src != null && src.isNotEmpty && rem != null && rem.isNotEmpty) {
      for (final t in _tracks.values) {
        if (t.sourceId == src && t.remoteId == rem) return t.id;
      }
    }
    // 3. 指纹 (albumArtist / album / title / duration ±2s)
    final title = _norm(asString(hint['title']));
    if (title.isEmpty) return null;
    final album = _norm(asString(hint['album']));
    final albumArtist = _norm(asString(hint['albumArtist']));
    final durationMs = asInt(hint['durationMs']);
    for (final t in _tracks.values) {
      if (_norm(t.title) != title) continue;
      if (_norm(t.album) != album) continue;
      if (_norm(t.albumArtist) != albumArtist) continue;
      if ((t.durationMs - durationMs).abs() <= 2000) return t.id;
    }
    return null;
  }

  String? resolveTrackRef(String ref) {
    if (ref.startsWith('root:')) {
      final rest = ref.substring(5);
      final colon = rest.indexOf(':');
      if (colon > 0) {
        final rootId = rest.substring(0, colon);
        final path = rest.substring(colon + 1);
        return _byRootPath['$rootId\n$path'];
      }
    } else if (ref.startsWith('cid:')) {
      final cid = ref.substring(4);
      for (final t in _tracks.values) {
        if (t.contentId == cid) return t.id;
      }
    } else if (ref.startsWith('src:')) {
      final rest = ref.substring(4);
      final colon = rest.indexOf(':');
      if (colon > 0) {
        final src = rest.substring(0, colon);
        final rem = rest.substring(colon + 1);
        for (final t in _tracks.values) {
          if (t.sourceId == src && t.remoteId == rem) return t.id;
        }
      }
    } else if (ref.startsWith('fp:')) {
      final parts = ref.substring(3).split('|');
      if (parts.length == 4) {
        final aa = _norm(parts[0]);
        final al = _norm(parts[1]);
        final ti = _norm(parts[2]);
        final sec = int.tryParse(parts[3]) ?? 0;
        for (final t in _tracks.values) {
          if (_norm(t.title) != ti) continue;
          if (_norm(t.album) != al) continue;
          if (_norm(t.albumArtist) != aa) continue;
          if (((t.durationMs / 1000).round() - sec).abs() <= 2) return t.id;
        }
      }
    }
    return null;
  }

  String _trackRefOf(Track t) {
    final root = _roots[t.rootId];
    if (root != null && root.kind != 'local') {
      return 'root:${t.rootId}:${t.path}';
    }
    if (t.contentId != null && t.contentId!.isNotEmpty) {
      return 'cid:${t.contentId}';
    }
    if (t.sourceId != null && t.remoteId != null) {
      return 'src:${t.sourceId}:${t.remoteId}';
    }
    return 'fp:${t.albumArtist}|${t.album}|${t.title}|${(t.durationMs / 1000).round()}';
  }

  Map<String, dynamic> _trackHintOf(Track t) => {
        'rootId': t.rootId,
        'path': t.path,
        if (t.contentId != null) 'contentId': t.contentId,
        if (t.sourceId != null) 'sourceId': t.sourceId,
        if (t.remoteId != null) 'remoteId': t.remoteId,
        'title': t.title,
        'artist': t.artist,
        'album': t.album,
        'albumArtist': t.albumArtist,
        'durationMs': t.durationMs,
      };

  void _appendOutbox({
    required String entity,
    required String entityId,
    required String op,
    required int rev,
    required int updatedAt,
    required Map<String, dynamic> payload,
  }) {
    final seq = ++_localSeq;
    _outbox.add({
      'seq': seq,
      'entity': entity,
      'entityId': entityId,
      'op': op,
      'rev': rev,
      'updatedAt': updatedAt,
      'deviceId': deviceId,
      'payload': payload,
    });
  }

  _PlaylistRow _requirePlaylist(String id) {
    final p = _playlists[id];
    if (p == null || p.deletedAt != null) {
      throw CoreException(
          CoreErrorCodes.notFound, yxTr('歌单不存在：{id}', {'id': id}));
    }
    return p;
  }

  List<_PlaylistItemRow> _liveItemsOf(String playlistId) {
    final list = [
      for (final i in _items.values)
        if (i.playlistId == playlistId && i.deletedAt == null) i,
    ]..sort((a, b) => a.sortKey.compareTo(b.sortKey));
    return list;
  }

  static bool _remoteWins(
    int remoteAt,
    String remoteDev,
    int localAt,
    String localDev,
  ) {
    if (remoteAt != localAt) return remoteAt > localAt;
    return remoteDev.compareTo(localDev) > 0;
  }

  static String _norm(String s) => s.trim().toLowerCase();

  static List<T> _slice<T>(List<T> list, int offset, int limit) {
    if (offset >= list.length || limit <= 0) return const [];
    final end = offset + limit > list.length ? list.length : offset + limit;
    return list.sublist(offset, end);
  }

  String _newId() {
    final ms = _now().millisecondsSinceEpoch.toRadixString(16).padLeft(12, '0');
    final buf = StringBuffer(ms);
    for (var i = 0; i < 20; i++) {
      buf.write(_random.nextInt(16).toRadixString(16));
    }
    final hex = buf.toString();
    return '${hex.substring(0, 8)}-${hex.substring(8, 12)}-'
        '7${hex.substring(13, 16)}-8${hex.substring(17, 20)}-'
        '${hex.substring(20, 32)}';
  }

  static Map<String, dynamic> _playlistToJson(_PlaylistRow p) => {
        'id': p.id,
        'name': p.name,
        'sortKey': p.sortKey,
        'createdAt': p.createdAt,
        'rev': p.rev,
        'updatedAt': p.updatedAt,
        'deviceId': p.deviceId,
        'deletedAt': p.deletedAt,
        'localOnly': p.localOnly,
      };

  static Map<String, dynamic> _trackToJson(Track t) => {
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
        'deletedAt': t.deletedAt,
      };

  // —— 简单可靠的分数索引（ASCII 字典序，字符集 0-9A-Za-z）——

  static const _alphabet =
      '0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz';

  static String _keyBetween(String? a, String? b) {
    final lo = a ?? '';
    final hi = b ?? '';
    if (lo.isEmpty && hi.isEmpty) return 'V';
    var i = 0;
    while (true) {
      final loIdx = i < lo.length ? _alphabet.indexOf(lo[i]) : 0;
      final hiIdx = hi.isEmpty
          ? _alphabet.length
          : (i < hi.length ? _alphabet.indexOf(hi[i]) : 0);
      final safeLo = loIdx < 0 ? 0 : loIdx;
      final safeHi = hiIdx < 0 ? _alphabet.length : hiIdx;
      if (safeHi - safeLo > 1) {
        final mid = (safeLo + safeHi) ~/ 2;
        return '${lo.substring(0, i < lo.length ? i : lo.length)}${_alphabet[mid]}';
      }
      i++;
      if (i > 64) return '${lo}V';
    }
  }
}
