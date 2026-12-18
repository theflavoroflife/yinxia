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

import 'package:yinxia/l10n/yx_l10n.dart';

import '../../app_version.dart';
import '../../features/lyrics/lyric_match.dart';
import '../../features/sources/stream_variant.dart'
    show kStreamVariantRelativeDir, parseStreamVariantSourceId;
import '../../features/sync/mailbox_catalog.dart' show encodeDriveCatalog;
import '../../features/sync/mailbox_layout.dart';
import '../core_client.dart';
import '../ffi/core_methods.dart';
import '../models/json.dart';
import '../models/lyrics.dart';
import '../models/track.dart';
import '../web/web_core_client.dart' show WebLyricsClient;
import 'cloud_library_store.dart';
import 'drive_web_api.dart';
import 'local_audio_metadata.dart'
    show audioExtensionOf, isSupportedLocalAudioFile, parseLocalAudioMeta;
import 'lrc_parser.dart';
import 'yxs_codec.dart';

/// 网页端直接扫描 Google Drive 音乐目录的结果统计。
class DriveScanResult {
  const DriveScanResult({
    required this.rootsScanned,
    required this.added,
    required this.updated,
    required this.removed,
    required this.total,
  });

  final int rootsScanned;
  final int added;
  final int updated;
  final int removed;
  final int total;

  bool get hasChanges => added > 0 || updated > 0 || removed > 0;
}

class DriveWebCoreClient implements CoreClient, WebLyricsClient {
  DriveWebCoreClient({
    required DriveWebApi drive,
    required CloudHttpClient http,
    required CloudCrypto crypto,
    Uint8List? syncKey,
    String libraryId = '',
    required String deviceId,
    String? deviceName,
    Duration flushDebounce = const Duration(seconds: 5),
    Duration playstateFlushDebounce = const Duration(seconds: 60),
    int compactSegmentThreshold = 6,
    String? Function()? lyricsProxyBaseUrl,
    DateTime Function()? now,
  })  : _drive = drive,
        _http = http,
        _crypto = crypto,
        _syncKey = syncKey,
        _libraryId = libraryId,
        _deviceId = deviceId,
        _deviceName = deviceName ?? yxTr('网页浏览器'),
        _flushDebounce = flushDebounce,
        _playstateFlushDebounce = playstateFlushDebounce,
        _compactSegmentThreshold = compactSegmentThreshold,
        _lyricsProxyBaseUrl = lyricsProxyBaseUrl,
        _now = now ?? DateTime.now,
        store = CloudLibraryStore(deviceId: deviceId, now: now);

  final DriveWebApi _drive;
  final CloudHttpClient _http;
  final CloudCrypto _crypto;
  Uint8List? _syncKey;
  String _libraryId;
  String? _cachedLibraryId;
  final String _deviceId;
  final String _deviceName;
  final Duration _flushDebounce;
  final Duration _playstateFlushDebounce;
  final int _compactSegmentThreshold;
  final String? Function()? _lyricsProxyBaseUrl;
  final DateTime Function() _now;

  final CloudLibraryStore store;

  final _events = StreamController<CoreEvent>.broadcast();
  final _lyricsCache = <String, Lyrics>{};
  final _cachedCatalogs =
      <String, ({int modifiedMs, Map<String, dynamic> body})>{};
  final _cachedChangesByKey = <String, Map<String, dynamic>>{};

  /// 云端省流副本索引（源 Drive fileId → 省流 .m4a 的 Drive fileId 与字节数）。
  final _streamVariants = <String, ({String id, int size})>{};
  Timer? _flushTimer;

  /// 查询某首云端曲目（按源 fileId）是否已有对应的省流副本。
  ({String id, int size})? streamVariantOf(String sourceFileId) =>
      _streamVariants[sourceFileId];

  /// 反向查找某个省流副本 fileId 对应的源 Google Drive 文件信息（用于省流副本
  /// 损坏或缺失时自动回退到原文件播放）。
  ({String fileId, String? format, int size})? originalInfoForVariant(
    String variantFileId,
  ) {
    if (variantFileId.isEmpty) return null;
    String? sourceFileId;
    for (final entry in _streamVariants.entries) {
      if (entry.value.id == variantFileId) {
        sourceFileId = entry.key;
        break;
      }
    }
    if (sourceFileId == null) return null;
    final track = store.trackByDriveFileId(sourceFileId);
    if (track != null) {
      return (
        fileId: sourceFileId,
        format: track.format,
        size: track.size,
      );
    }
    return (fileId: sourceFileId, format: null, size: 0);
  }

  int get streamVariantCount => _streamVariants.length;
  int _flushDeadlineMs = 0;
  Future<void>? _flushInFlight;
  bool _compacting = false;
  bool _disposed = false;

  /// 是否已登录并解锁了 Google Drive 同步库。
  bool get isCloudConnected => _syncKey != null && _libraryId.isNotEmpty;

  /// 已绑定（或离线缓存预览中）的同步库 id。
  String get activeOrCachedLibraryId =>
      _libraryId.isNotEmpty ? _libraryId : (_cachedLibraryId ?? '');

  /// 登录并解锁 Google Drive 后把同步密钥与库 id 接到当前客户端上（无需重建页面）。
  /// 如果换了一个不同的同步库，自动清空旧云端曲目，保留已导入的本机浏览器曲目。
  void attachCloudLibrary({
    required String libraryId,
    required Uint8List syncKey,
  }) {
    final prevLib = activeOrCachedLibraryId;
    if (prevLib.isNotEmpty && prevLib != libraryId) {
      store.clearCloudData();
      _cachedCatalogs.clear();
      _cachedChangesByKey.clear();
      _lyricsCache.clear();
      _streamVariants.clear();
    }
    _libraryId = libraryId;
    _cachedLibraryId = libraryId;
    _syncKey = Uint8List.fromList(syncKey);
    lastSyncError = null;
  }

  /// 退出 Google Drive：解绑密钥并清空云端数据与待上传状态，保留当前导入的本机曲目。
  void detachCloudLibrary({bool clearCloudTracks = true}) {
    _flushTimer?.cancel();
    _flushTimer = null;
    _flushDeadlineMs = 0;
    _syncKey = null;
    _libraryId = '';
    _cachedLibraryId = null;
    lastSyncAtMs = 0;
    lastSyncError = null;
    if (clearCloudTracks) {
      store.clearCloudData();
      _cachedCatalogs.clear();
      _cachedChangesByKey.clear();
      _lyricsCache.clear();
      _streamVariants.clear();
    }
    _emitLibraryChanged();
  }

  /// 从浏览器 localStorage 恢复上次保存的本地曲库快照，让刷新或未登录时也能
  /// 零等待渲染上次的云端曲目与歌单。
  bool loadLocalCache(String rawJson, {bool allowAnyLibrary = false}) {
    if (rawJson.isEmpty) return false;
    try {
      final decoded = jsonDecode(rawJson);
      if (decoded is! Map<String, dynamic>) return false;
      if (decoded['version'] != 1) return false;
      final cachedLibId = asString(decoded['libraryId']);
      if (cachedLibId.isEmpty) return false;
      if (!allowAnyLibrary &&
          _libraryId.isNotEmpty &&
          cachedLibId != _libraryId) {
        return false;
      }
      _cachedLibraryId = cachedLibId;
      final catalogs = decoded['catalogs'];
      if (catalogs is List) {
        for (final item in catalogs) {
          if (item is! Map<String, dynamic>) continue;
          final key = asString(item['key']);
          final modMs = asInt(item['modifiedMs']);
          final body = item['body'];
          if (key.isNotEmpty && body is Map<String, dynamic>) {
            _cachedCatalogs[key] = (modifiedMs: modMs, body: body);
            store.loadCatalog(body);
          }
        }
      }
      final changes = decoded['changes'];
      if (changes is List) {
        final list = <Map<String, dynamic>>[];
        for (final item in changes) {
          if (item is Map<String, dynamic>) {
            list.add(item);
            _rememberChangeForCache(item);
          }
        }
        if (list.isNotEmpty) store.applyChanges(list);
      }
      final cursors = decoded['peerCursors'];
      if (cursors is Map) {
        cursors.forEach((k, v) {
          if (k is String && v is num) {
            store.peerCursors[k] = v.toInt();
          }
        });
      }
      final seq = asInt(decoded['localSeq']);
      if (seq > 0) store.seedLocalSeq(seq);
      final variants = decoded['streamVariants'];
      if (variants is Map) {
        variants.forEach((k, v) {
          if (k is String && v is List && v.length >= 2) {
            final id = asString(v[0]);
            final size = asInt(v[1]);
            if (id.isNotEmpty) {
              _streamVariants[k] = (id: id, size: size);
            }
          }
        });
      }
      store.retryPending();
      return store.cloudTrackCount > 0;
    } on Object {
      return false;
    }
  }

  /// 导出当前云端曲库与已同步状态的轻量 JSON 快照（不含临时本地浏览器曲目）。
  String exportLocalCache() {
    final libId = activeOrCachedLibraryId;
    if (libId.isEmpty) return '';
    return jsonEncode({
      'version': 1,
      'libraryId': libId,
      'localSeq': store.localSeq,
      'peerCursors': store.peerCursors,
      'catalogs': [
        for (final e in _cachedCatalogs.entries)
          {
            'key': e.key,
            'modifiedMs': e.value.modifiedMs,
            'body': e.value.body,
          },
      ],
      'changes': _cachedChangesByKey.values.toList(),
      if (_streamVariants.isNotEmpty)
        'streamVariants': {
          for (final e in _streamVariants.entries)
            e.key: [e.value.id, e.value.size],
        },
    });
  }

  /// 免登录导入一批本机浏览器音频，立刻刷新曲库界面。
  ({List<String> trackIds, List<String> revokedUrls}) addLocalTracks(
    List<LocalBrowserTrackInput> items,
  ) {
    final res = store.addLocalTracks(items);
    if (res.trackIds.isNotEmpty) {
      _emitLibraryChanged();
    }
    return res;
  }

  /// 后台异步探测到本地音频时长后回填；批量回填时可最后调用 [notifyLibraryChanged]。
  bool updateLocalTrackDuration(
    String trackId,
    int durationMs, {
    bool emitEvent = true,
  }) {
    final changed = store.updateLocalTrackDuration(trackId, durationMs);
    if (changed && emitEvent) {
      _emitLibraryChanged();
    }
    return changed;
  }

  /// 清空本次导入的所有本机浏览器曲目，返回需释放的 Blob URL 列表。
  List<String> clearLocalTracks() {
    final urls = store.clearLocalTracks();
    _emitLibraryChanged();
    return urls;
  }

  /// 手动通知 UI 刷新曲库（例如一批异步时长探测结束时）。
  void notifyLibraryChanged() => _emitLibraryChanged();

  bool isLocalTrack(String trackId) => store.isLocalTrack(trackId);
  String? localAudioUrlOf(String trackId) => store.localAudioUrlOf(trackId);
  String? localCoverUrlOf(String trackId) => store.localCoverUrlOf(trackId);

  void _rememberChangeForCache(Map<String, dynamic> c) {
    final entity = asString(c['entity']);
    final entityId = asString(c['entityId']);
    if (entity.isEmpty || entityId.isEmpty) return;
    // 保留同一实体的最新记录（history 允许不同播放时间戳并存，上限 300 条）。
    final key = entity == 'history'
        ? 'history:${asInt(c['updatedAt'])}:$entityId'
        : '$entity:$entityId';
    final prev = _cachedChangesByKey[key];
    if (prev == null || asInt(c['updatedAt']) >= asInt(prev['updatedAt'])) {
      _cachedChangesByKey[key] = c;
    }
  }

  String get libraryId => _libraryId;
  String get deviceId => _deviceId;
  int lastSyncAtMs = 0;
  String? lastSyncError;

  @override
  Stream<CoreEvent> get events => _events.stream;

  String get _libraryDir =>
      MailboxLayout.libraryDir(MailboxLayout.googleSyncHome, _libraryId);

  String get _devicesDir => MailboxLayout.devicesDir(_libraryDir);

  /// 从 Google Drive 并行拉取所有设备的 `catalog.yxs` 和投递箱分段 / 快照。
  Future<void> syncFromDrive() async {
    final syncKey = _syncKey;
    if (_disposed || syncKey == null || _libraryId.isEmpty) return;
    try {
      await flushChanges();
      final devDirs = await _drive.listAppDataDir(_devicesDir);
      final validDirs = [
        for (final d in devDirs)
          if (d.isFolder && d.name.isNotEmpty) d,
      ];

      // 1. 并行列出所有设备目录。
      final peerEntries = await _mapParallel(
        validDirs,
        (d) async {
          final files = await _drive.listAppDataDir('$_devicesDir/${d.name}');
          return (author: d.name, files: files);
        },
        concurrency: 6,
      );

      // 2. 并行下载并解密有更新的 catalog.yxs（修改时间与本地缓存一致的直接跳过下载）。
      final catalogTasks = <({String key, String author, DriveFileEntry file})>[
        for (final peer in peerEntries)
          for (final f in peer.files)
            if (!f.isFolder && f.name == MailboxLayout.catalogMeta)
              if (_cachedCatalogs['${peer.author}:${f.id}']?.modifiedMs !=
                  f.modifiedTimeMs)
                (key: '${peer.author}:${f.id}', author: peer.author, file: f),
      ];
      final loadedCatalogs = await _mapParallel(
        catalogTasks,
        (t) async {
          try {
            final blob = await _drive.downloadFileBytes(t.file.id);
            final body = await openMetaYxs(
              _crypto,
              key: syncKey,
              libraryId: _libraryId,
              author: t.author,
              fileName: t.file.name,
              expectedKind: 'catalog',
              blob: blob,
            );
            return (key: t.key, modifiedMs: t.file.modifiedTimeMs, body: body);
          } on Object {
            // 坏文件 / 解不开跳过，不影响其他设备。
            return null;
          }
        },
        concurrency: 6,
      );
      for (final item in loadedCatalogs) {
        if (item != null) {
          _cachedCatalogs[item.key] = (
            modifiedMs: item.modifiedMs,
            body: item.body,
          );
          store.loadCatalog(item.body);
        }
      }

      // 3. 并行下载并合入所有设备（含本设备过去发出去的）的快照和增量分段。
      await _ingestAllPeers(peerEntries);

      // 4. 顺手拉取云端省流副本目录（单次列目录，目录不存在时静默忽略）。
      await refreshStreamVariants();

      store.retryPending();
      lastSyncAtMs = _now().millisecondsSinceEpoch;
      lastSyncError = null;
      _emitLibraryChanged();
    } on Object catch (e) {
      lastSyncError = '$e';
      rethrow;
    }
  }

  /// 刷新 `appDataFolder/yinxia-stream/v1` 下的省流副本映射表。
  Future<void> refreshStreamVariants() async {
    try {
      final entries = await _drive.listAppDataDir(kStreamVariantRelativeDir);
      final next = <String, ({String id, int size})>{};
      for (final entry in entries) {
        if (entry.isFolder) continue;
        final srcId = parseStreamVariantSourceId(entry.name);
        if (srcId != null) {
          next[srcId] = (id: entry.id, size: entry.size);
        }
      }
      _streamVariants
        ..clear()
        ..addAll(next);
    } on Object {
      // 目录尚未生成或暂时不可达时不阻断同步。
    }
  }

  /// 直接扫描已关联的 Google Drive 音乐文件夹（design.md §24.11）：
  ///   1. 递归列目录，与当前内存曲库按 `(fileId, size, mtime)` 增量比对；
  ///   2. 仅对新增 / 有修改的音频用 Range 拉前 256 KB 文件头解析标签与时长；
  ///   3. 立刻合入内存曲库并刷新界面；若有增删改，自动加密发布最新的 `catalog.yxs`
  ///      回 Drive，让其他网页端也能共享，彻底摆脱 PC 端中转扫描。
  Future<DriveScanResult> scanDriveFolders() async {
    final syncKey = _syncKey;
    if (_disposed || syncKey == null || _libraryId.isEmpty) {
      return DriveScanResult(
        rootsScanned: 0,
        added: 0,
        updated: 0,
        removed: 0,
        total: store.cloudTrackCount,
      );
    }

    final roots = store.driveRoots;
    if (roots.isEmpty) {
      return DriveScanResult(
        rootsScanned: 0,
        added: 0,
        updated: 0,
        removed: 0,
        total: store.cloudTrackCount,
      );
    }

    final scanNowMs = _now().millisecondsSinceEpoch;
    var totalAdded = 0;
    var totalUpdated = 0;
    var totalRemoved = 0;

    for (final root in roots) {
      final rootFolderId = root.locator!;
      final remoteFiles = await _walkDriveAudioFolder(rootFolderId);
      final existingList = store.tracksOfRoot(root.id);
      final existingByPath = <String, Track>{
        for (final t in existingList) t.path: t,
      };
      final existingByLocator = <String, Track>{
        for (final t in existingList)
          if (t.locator != null && t.locator!.isNotEmpty) t.locator!: t,
      };

      final unchanged = <Track>[];
      final toProbe = <({String relPath, DriveFileEntry entry, Track? prev})>[];
      final presentPaths = <String>{};

      for (final item in remoteFiles) {
        presentPaths.add(item.relPath);
        final prev =
            existingByPath[item.relPath] ?? existingByLocator[item.entry.id];
        final isSameFile = prev != null &&
            prev.path == item.relPath &&
            prev.locator == item.entry.id &&
            prev.size == item.entry.size &&
            (prev.mtime ~/ 1000) == (item.entry.modifiedTimeMs ~/ 1000) &&
            prev.title.isNotEmpty;
        if (isSameFile) {
          unchanged.add(prev);
        } else {
          toProbe.add((relPath: item.relPath, entry: item.entry, prev: prev));
        }
      }

      // 仅对新增 / 变动文件并发拉取前 256 KB 文件头解析标签（不拉整首音频）。
      final probedTracks = await _mapParallel(
        toProbe,
        (job) async {
          Uint8List? header;
          if (job.entry.size > 0) {
            final end = job.entry.size < 262144 ? job.entry.size - 1 : 262143;
            try {
              header = await _drive.downloadFileRange(
                job.entry.id,
                start: 0,
                end: end,
              );
            } on Object {
              // Range 读取失败时退回文件名拆解，保证新歌仍可入库和播放。
              header = null;
            }
          }
          final meta = parseLocalAudioMeta(
            relativePath: job.relPath,
            headerBytes: header,
          );
          final format = meta.format.isNotEmpty
              ? meta.format
              : audioExtensionOf(job.entry.name);
          final id = job.prev?.id ?? 'gdrive:${root.id}:${job.entry.id}';
          final durationMs = meta.durationMs > 0
              ? meta.durationMs
              : (job.prev?.durationMs ?? 0);
          return Track(
            id: id,
            rootId: root.id,
            path: job.relPath,
            locator: job.entry.id,
            contentId: job.prev?.contentId,
            title: meta.title.isEmpty ? job.entry.name : meta.title,
            artist: meta.artist,
            album: meta.album,
            albumArtist: meta.artist,
            trackNo: meta.trackNo,
            discNo: job.prev?.discNo ?? 0,
            year: job.prev?.year ?? 0,
            genre: job.prev?.genre ?? '',
            durationMs: durationMs,
            bitrate: job.prev?.bitrate ?? 0,
            sampleRate: job.prev?.sampleRate ?? 0,
            channels: job.prev?.channels ?? 0,
            format: format.isEmpty ? null : format,
            size: job.entry.size,
            mtime: (job.entry.modifiedTimeMs ~/ 1000) * 1000,
            coverId: job.prev?.coverId,
            sourceId: job.prev?.sourceId,
            remoteId: job.prev?.remoteId,
            addedAt: job.prev?.addedAt ?? scanNowMs,
            rev: (job.prev?.rev ?? 0) + 1,
            updatedAt: scanNowMs,
            deletedAt: null,
          );
        },
        concurrency: 8,
      );

      final diff = store.applyDriveRootScan(
        rootId: root.id,
        scannedTracks: [...unchanged, ...probedTracks],
        presentPaths: presentPaths,
        scannedAtMs: scanNowMs,
      );
      totalAdded += diff.added;
      totalUpdated += diff.updated;
      totalRemoved += diff.removed;
    }

    if (totalAdded > 0 || totalUpdated > 0 || totalRemoved > 0) {
      await _publishWebCatalog(syncKey, scanNowMs);
      lastSyncAtMs = scanNowMs;
      lastSyncError = null;
      _emitLibraryChanged();
    }

    return DriveScanResult(
      rootsScanned: roots.length,
      added: totalAdded,
      updated: totalUpdated,
      removed: totalRemoved,
      total: store.cloudTrackCount,
    );
  }

  /// 广度优先并发递归遍历一个 Google Drive 音乐文件夹，返回全部受支持音频文件。
  Future<List<({String relPath, DriveFileEntry entry})>> _walkDriveAudioFolder(
    String rootFolderId,
  ) async {
    final visited = <String>{rootFolderId};
    final out = <({String relPath, DriveFileEntry entry})>[];
    var frontier = <({String folderId, String prefix})>[
      (folderId: rootFolderId, prefix: ''),
    ];

    while (frontier.isNotEmpty) {
      final level = frontier;
      frontier = <({String folderId, String prefix})>[];
      final listings = await _mapParallel(
        level,
        (dir) async {
          final entries = await _drive.listDriveDir(dir.folderId);
          return (prefix: dir.prefix, entries: entries);
        },
        concurrency: 8,
      );
      for (final item in listings) {
        final nameCounts = <String, int>{};
        for (final entry in item.entries) {
          if (entry.name.isEmpty || entry.name.startsWith('.')) continue;
          nameCounts.update(entry.name, (c) => c + 1, ifAbsent: () => 1);
        }
        for (final entry in item.entries) {
          if (entry.name.isEmpty || entry.name.startsWith('.')) continue;
          final seg = _drivePathSegment(
            entry,
            duplicate: (nameCounts[entry.name] ?? 0) > 1,
          );
          final rel = item.prefix.isEmpty ? seg : '${item.prefix}/$seg';
          if (entry.isFolder) {
            if (visited.add(entry.id)) {
              frontier.add((folderId: entry.id, prefix: rel));
            }
          } else if (isSupportedLocalAudioFile(entry.name)) {
            out.add((relPath: rel, entry: entry));
          }
        }
      }
    }
    return out;
  }

  /// 与桌面/移动端 `GDriveProvider._segment` 保持一致的路径段编码与重名消歧，
  /// 确保网页直扫出来的相对路径能直接命中桌面端已扫过的旧曲目记录。
  static String _drivePathSegment(
    DriveFileEntry entry, {
    required bool duplicate,
  }) {
    final name = entry.name
        .replaceAll('%', '%25')
        .replaceAll('/', '%2F')
        .replaceAll(r'\', '%5C')
        .replaceAll(':', '%3A')
        .replaceAll(RegExp(r'[\x00-\x1F]'), '_');
    final safe =
        name == '.' || name == '..' || name.isEmpty ? '%00$name' : name;
    if (!duplicate) return safe;
    final suffix = '%ID-${entry.id}';
    final dot = entry.isFolder ? -1 : safe.lastIndexOf('.');
    return dot > 0
        ? '${safe.substring(0, dot)}$suffix${safe.substring(dot)}'
        : '$safe$suffix';
  }

  /// 把网页端扫描得到的最新云端曲库加密发布为自己的 `devices/<me>/catalog.yxs`。
  Future<void> _publishWebCatalog(Uint8List syncKey, int nowMs) async {
    final payload = encodeDriveCatalog(
      roots: store.driveRoots,
      tracks: store.cloudTracks,
      updatedAtMs: nowMs,
    );
    final sealed = await sealMetaYxs(
      _crypto,
      key: syncKey,
      libraryId: _libraryId,
      author: _deviceId,
      fileName: MailboxLayout.catalogMeta,
      kind: 'catalog',
      appVersion: appVersion,
      nowMs: nowMs,
      body: payload.body,
    );
    final myDir = MailboxLayout.deviceDir(_libraryDir, _deviceId);
    await _drive.writeAppDataBytes(
        '$myDir/${MailboxLayout.catalogMeta}', sealed);
    // 清理旧的缓存条目并写入最新一份，保证刷新秒进时立即可见新歌。
    _cachedCatalogs.clear();
    _cachedCatalogs['$_deviceId:web-scan'] = (
      modifiedMs: nowMs,
      body: payload.body,
    );
  }

  Future<void> _ingestAllPeers(
    List<({String author, List<DriveFileEntry> files})> peerEntries,
  ) async {
    final plans = <_PeerIngestPlan>[];
    final downloadJobs = <_MailboxDownloadJob>[];

    for (final peer in peerEntries) {
      final author = peer.author;
      final last = store.peerCursors[author] ?? 0;
      final snaps = <({int upTo, DriveFileEntry file})>[];
      final segs = <({int from, int to, DriveFileEntry file})>[];
      var maxPublished = 0;

      for (final f in peer.files) {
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
          if (s.to > last) s,
      ];
      // 只要有覆盖到比当前游标更新的快照，且能省下多个分段（或存在缺口），直接走快照。
      final snap =
          snaps.isNotEmpty && snaps.first.upTo > last ? snaps.first : null;
      final useSnap = snap != null &&
          (newerSegs.isEmpty ||
              newerSegs.first.from > last + 1 ||
              newerSegs.length > 1);
      final afterSnapCursor = useSnap ? snap.upTo : last;
      final segsToFetch = [
        for (final s in newerSegs)
          if (s.to > afterSnapCursor) s,
      ];

      final plan = _PeerIngestPlan(
        author: author,
        initialCursor: last,
        snapToFetch: useSnap ? snap.file : null,
        segsToFetch: [for (final s in segsToFetch) s.file],
        allOwnSegs:
            author == _deviceId ? [for (final s in segs) s.file] : const [],
        allOwnSnaps:
            author == _deviceId ? [for (final s in snaps) s.file] : const [],
        maxPublished: maxPublished,
      );
      plans.add(plan);
      if (plan.snapToFetch != null) {
        downloadJobs.add(_MailboxDownloadJob(
          author: author,
          file: plan.snapToFetch!,
        ));
      }
      for (final f in plan.segsToFetch) {
        downloadJobs.add(_MailboxDownloadJob(author: author, file: f));
      }
    }

    // 统一并发下载并解密所有需要拉取的快照与分段（上限 6 并发，避免串行几十轮 RTT）。
    final syncKey = _syncKey!;
    final decodedList = await _mapParallel(
      downloadJobs,
      (job) async {
        try {
          final blob = await _drive.downloadFileBytes(job.file.id);
          return await openMailboxFileYxs(
            _crypto,
            key: syncKey,
            libraryId: _libraryId,
            author: job.author,
            fileName: job.file.name,
            blob: blob,
          );
        } on Object {
          return null;
        }
      },
      concurrency: 6,
    );
    final decodedByFileId = <String, DecodedMailboxFile>{};
    for (var i = 0; i < downloadJobs.length; i++) {
      final decoded = decodedList[i];
      if (decoded != null) {
        decodedByFileId[downloadJobs[i].file.id] = decoded;
      }
    }

    // 按设备和分段顺序确定性合入内存曲库。
    for (final plan in plans) {
      var cursor = plan.initialCursor;
      final ownAccumulated = <Map<String, dynamic>>[];

      if (plan.snapToFetch != null) {
        final decoded = decodedByFileId[plan.snapToFetch!.id];
        if (decoded != null) {
          if (plan.author == _deviceId) {
            ownAccumulated.addAll(decoded.changes);
          }
          final fresh = [
            for (final c in decoded.changes)
              if (asInt(c['seq']) > cursor) c,
          ];
          for (final c in fresh) {
            _rememberChangeForCache(c);
          }
          store.applyChanges(fresh);
          if (decoded.to > cursor) cursor = decoded.to;
        }
      }

      for (final f in plan.segsToFetch) {
        final decoded = decodedByFileId[f.id];
        if (decoded == null) continue;
        if (plan.author == _deviceId) {
          ownAccumulated.addAll(decoded.changes);
        }
        final fresh = [
          for (final c in decoded.changes)
            if (asInt(c['seq']) > cursor) c,
        ];
        for (final c in fresh) {
          _rememberChangeForCache(c);
        }
        store.applyChanges(fresh);
        if (decoded.to > cursor) cursor = decoded.to;
      }

      store.peerCursors[plan.author] = cursor;

      // 本浏览器的目录如果已经积累了较多零散分段（例如长期使用或每分钟刷盘留下的），
      // 后台合并成单个 snap-*.yxs 并清理旧分段，不阻塞主界面进入。
      // 即使命中了本地缓存（initialCursor > 0）也要触发压缩，避免碎片无限堆积。
      if (plan.author == _deviceId &&
          plan.allOwnSegs.length >= _compactSegmentThreshold &&
          plan.maxPublished > 0) {
        final allFetchedOk = (plan.snapToFetch == null ||
                decodedByFileId.containsKey(plan.snapToFetch!.id)) &&
            plan.segsToFetch.every((f) => decodedByFileId.containsKey(f.id));
        if (plan.initialCursor == 0 &&
            allFetchedOk &&
            ownAccumulated.isNotEmpty) {
          unawaited(_compactOwnMailbox(
            upTo: plan.maxPublished,
            rawChanges: ownAccumulated,
            oldSegs: plan.allOwnSegs,
            oldSnaps: plan.allOwnSnaps,
          ));
        } else {
          unawaited(_compactOwnMailboxFromDrive(
            upTo: plan.maxPublished,
            allOwnSegs: plan.allOwnSegs,
            allOwnSnaps: plan.allOwnSnaps,
            alreadyDecoded: decodedByFileId,
          ));
        }
      }
    }
  }

  /// 命中本地缓存后（initialCursor > 0）的后台压缩：先从远端补齐最新快照及其后的
  /// 全部分段，全部校验成功后再写出单个新快照并清理旧分段与旧快照（任一文件读取失败
  /// 则中止且不删任何旧文件，确保零数据丢失）。
  Future<void> _compactOwnMailboxFromDrive({
    required int upTo,
    required List<DriveFileEntry> allOwnSegs,
    required List<DriveFileEntry> allOwnSnaps,
    required Map<String, DecodedMailboxFile> alreadyDecoded,
  }) async {
    final syncKey = _syncKey;
    if (_disposed || _compacting || syncKey == null || _libraryId.isEmpty) {
      return;
    }
    _compacting = true;
    try {
      final baseSnap = allOwnSnaps.isNotEmpty ? allOwnSnaps.first : null;
      final baseUpTo = baseSnap == null
          ? 0
          : (MailboxLayout.parseSnapshot(baseSnap.name) ?? 0);
      final filesToRead = <DriveFileEntry>[
        if (baseSnap != null && baseUpTo > 0) baseSnap,
        for (final f in allOwnSegs)
          if ((MailboxLayout.parseSegment(f.name)?.to ?? 0) > baseUpTo) f,
      ];
      if (filesToRead.isEmpty) return;

      final decodedList = await _mapParallel(
        filesToRead,
        (file) async {
          final cached = alreadyDecoded[file.id];
          if (cached != null) return cached;
          try {
            final blob = await _drive.downloadFileBytes(file.id);
            return await openMailboxFileYxs(
              _crypto,
              key: syncKey,
              libraryId: _libraryId,
              author: _deviceId,
              fileName: file.name,
              blob: blob,
            );
          } on Object {
            return null;
          }
        },
        concurrency: 6,
      );

      // 只要有任一必要文件没读到或解不开，立刻中止且不删旧文件，等下次再压缩。
      if (_disposed || decodedList.any((d) => d == null)) return;
      final rawChanges = <Map<String, dynamic>>[
        for (final d in decodedList) ...d!.changes,
      ];
      await _writeCompactedSnapshotAndPrune(
        syncKey: syncKey,
        upTo: upTo,
        rawChanges: rawChanges,
        oldSegs: allOwnSegs,
        oldSnaps: allOwnSnaps,
      );
    } on Object {
      // 压缩失败不影响正常使用，下次再试。
    } finally {
      _compacting = false;
    }
  }

  /// 后台将本浏览器目录下多个旧分段压缩为单个 `snap-<upTo>.yxs` 并删掉已覆盖旧文件。
  Future<void> _compactOwnMailbox({
    required int upTo,
    required List<Map<String, dynamic>> rawChanges,
    required List<DriveFileEntry> oldSegs,
    required List<DriveFileEntry> oldSnaps,
  }) async {
    final syncKey = _syncKey;
    if (_disposed || _compacting || syncKey == null || _libraryId.isEmpty) {
      return;
    }
    _compacting = true;
    try {
      await _writeCompactedSnapshotAndPrune(
        syncKey: syncKey,
        upTo: upTo,
        rawChanges: rawChanges,
        oldSegs: oldSegs,
        oldSnaps: oldSnaps,
      );
    } on Object {
      // 压缩失败不影响正常使用，下次再试。
    } finally {
      _compacting = false;
    }
  }

  Future<void> _writeCompactedSnapshotAndPrune({
    required Uint8List syncKey,
    required int upTo,
    required List<Map<String, dynamic>> rawChanges,
    required List<DriveFileEntry> oldSegs,
    required List<DriveFileEntry> oldSnaps,
  }) async {
    // 同一个 (entity, entityId) 只保留 seq 最大的一条，极大缩小快照体积。
    final latestByKey = <String, Map<String, dynamic>>{};
    for (final c in rawChanges) {
      final entity = asString(c['entity']);
      final entityId = asString(c['entityId']);
      final key = '$entity:$entityId';
      final prev = latestByKey[key];
      if (prev == null || asInt(c['seq']) >= asInt(prev['seq'])) {
        latestByKey[key] = c;
      }
    }
    final compacted = latestByKey.values.toList()
      ..sort((a, b) => asInt(a['seq']).compareTo(asInt(b['seq'])));
    if (compacted.isEmpty) return;

    final nowMs = _now().millisecondsSinceEpoch;
    final snap = await buildSnapshotYxs(
      _crypto,
      key: syncKey,
      libraryId: _libraryId,
      author: _deviceId,
      appVersion: appVersion,
      nowMs: nowMs,
      upTo: upTo,
      changes: compacted,
    );
    final myDir = MailboxLayout.deviceDir(_libraryDir, _deviceId);
    await _drive.writeAppDataBytes('$myDir/${snap.name}', snap.data);

    final toDelete = <DriveFileEntry>[
      ...oldSegs,
      for (final s in oldSnaps)
        if (s.name != snap.name) s,
    ];
    await _mapParallel(
      toDelete,
      (f) => _drive.deleteFile(f.id).catchError((Object _) {}),
      concurrency: 6,
    );
  }

  /// 有限并发异步映射（保持与输入相同的顺序）。
  static Future<List<R>> _mapParallel<T, R>(
    List<T> items,
    Future<R> Function(T item) task, {
    required int concurrency,
  }) async {
    if (items.isEmpty) return <R>[];
    final out = List<R?>.filled(items.length, null);
    var next = 0;
    final workerCount = items.length < concurrency ? items.length : concurrency;
    await Future.wait([
      for (var w = 0; w < workerCount; w++)
        () async {
          while (true) {
            final idx = next++;
            if (idx >= items.length) break;
            out[idx] = await task(items[idx]);
          }
        }(),
    ]);
    return [for (final v in out) v as R];
  }

  /// 立刻把本机待发布的变更写回 Google Drive。
  Future<void> flushChanges() {
    _flushTimer?.cancel();
    _flushTimer = null;
    _flushDeadlineMs = 0;
    if (_disposed || !isCloudConnected || !store.hasPendingPublish) {
      return Future.value();
    }
    final running = _flushInFlight;
    if (running != null) return running;
    return _flushInFlight =
        _doFlush().whenComplete(() => _flushInFlight = null);
  }

  Future<void> _doFlush() async {
    final syncKey = _syncKey;
    if (syncKey == null || _libraryId.isEmpty) return;
    final batch = store.drainOutbox();
    if (batch.changes.isEmpty) return;
    try {
      final nowMs = _now().millisecondsSinceEpoch;
      final seg = await buildSegmentYxs(
        _crypto,
        key: syncKey,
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
        key: syncKey,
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
      for (final c in batch.changes) {
        _rememberChangeForCache(c);
      }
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

  void _scheduleFlush({Duration? delay}) {
    if (_disposed || !isCloudConnected || !store.hasPendingPublish) return;
    final wait = delay ?? _flushDebounce;
    final targetDeadline = _now().millisecondsSinceEpoch + wait.inMilliseconds;
    // 如果已经有更早到期的定时器（例如刚改过收藏/歌单的 5s 定时器），不要被
    // 播放进度的 60s 定时器推迟；反之新操作更急则缩短等待。
    if (_flushTimer != null &&
        _flushDeadlineMs > 0 &&
        _flushDeadlineMs <= targetDeadline) {
      return;
    }
    _flushTimer?.cancel();
    _flushDeadlineMs = targetDeadline;
    _flushTimer = Timer(wait, () {
      _flushTimer = null;
      _flushDeadlineMs = 0;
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

    // 0. 浏览器本地导入的曲目：优先使用同目录同名 .lrc。
    final localLrc = store.localLrcOf(trackId);
    if (localLrc != null && localLrc.trim().isNotEmpty) {
      final parsed = parseLrc(localLrc, source: 'sidecar');
      if (parsed.lines.isNotEmpty) {
        _lyricsCache[trackId] = parsed;
        return parsed;
      }
    }

    // 1. 已连接 Google Drive 时找同目录同名 .lrc。
    final loc = isCloudConnected ? store.driveLocationOf(trackId) : null;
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

    // 2. 在线歌词：若已配置 Cloudflare Worker 则优先代理 QQ 音乐中文词库，
    //    随后兜底 LRCLIB（精确 /api/get + 清洗主干标题 + 模糊 /api/search 打分）。
    try {
      final data = store.getTrack(trackId);
      final t = data['track'] as Map<String, dynamic>;
      final title = asString(t['title']).trim();
      final artist = asString(t['artist']).trim();
      final albumArtist = asString(t['albumArtist']).trim();
      final displayArtist = artist.isNotEmpty ? artist : albumArtist;
      final album = asString(t['album']).trim();
      final durationMs = asInt(t['durationMs']);
      if (title.isNotEmpty) {
        final query = LyricsQuery(
          title: title,
          artist: displayArtist,
          album: album,
          durationMs: durationMs,
        );

        // 2a. 可选 Cloudflare Worker QQ 音乐歌词代理（解决浏览器 CORS，补齐中文老歌）。
        final proxyLyrics = await _fetchWorkerQqLyrics(query);
        if (proxyLyrics != null && proxyLyrics.lines.isNotEmpty) {
          _lyricsCache[trackId] = proxyLyrics;
          return proxyLyrics;
        }

        // 2b. LRCLIB（公开 CORS）：先精确 /api/get（原标题 → 清洗主干），再模糊 /api/search。
        final lrclibLyrics = await _fetchLrclibLyrics(query);
        if (lrclibLyrics != null && lrclibLyrics.lines.isNotEmpty) {
          _lyricsCache[trackId] = lrclibLyrics;
          return lrclibLyrics;
        }
      }
    } on Object {
      // 在线歌词失败不算错。
    }

    _lyricsCache[trackId] = Lyrics.none;
    return Lyrics.none;
  }

  Future<Lyrics?> _fetchWorkerQqLyrics(LyricsQuery query) async {
    final base = _lyricsProxyBaseUrl?.call()?.trim();
    if (base == null || base.isEmpty) return null;
    try {
      final root = Uri.parse(base);
      final uri = root.replace(
        path: '${root.path.replaceFirst(RegExp(r'/+$'), '')}/lyrics/qq',
        queryParameters: {
          'title': query.title,
          if (query.cleanTitle != query.title) 'cleanTitle': query.cleanTitle,
          if (query.artist.isNotEmpty) 'artist': query.artist,
          if (query.durationMs > 0) 'durationMs': '${query.durationMs}',
        },
      );
      final res = await _http.request('GET', uri);
      if (res.status != 200) return null;
      final decoded = jsonDecode(res.bodyText);
      if (decoded is! Map<String, dynamic>) return null;
      final text = asString(decoded['lyric']).trim();
      if (text.isEmpty) return null;
      final parsed = parseLrc(
        text,
        source: 'online',
        provider: 'qq',
        providerName: yxTr('QQ 音乐'),
      );
      return parsed.lines.isNotEmpty ? parsed : null;
    } on Object {
      return null;
    }
  }

  Future<Lyrics?> _fetchLrclibLyrics(LyricsQuery query) async {
    final durationSec = (query.durationMs / 1000).round();
    Future<Lyrics?> tryGet(String trackName, {bool withAlbum = true}) async {
      final uri = Uri.https('lrclib.net', '/api/get', {
        'track_name': trackName,
        if (query.artist.isNotEmpty) 'artist_name': query.artist,
        if (withAlbum && query.album.isNotEmpty) 'album_name': query.album,
        if (durationSec > 0) 'duration': '$durationSec',
      });
      final res = await _http.request('GET', uri);
      if (res.status != 200) return null;
      final decoded = jsonDecode(res.bodyText);
      if (decoded is! Map<String, dynamic>) return null;
      return _parseLrclibEntry(decoded);
    }

    final exact = await tryGet(query.title, withAlbum: true) ??
        (query.album.isNotEmpty
            ? await tryGet(query.title, withAlbum: false)
            : null) ??
        (query.cleanTitle != query.title
            ? await tryGet(query.cleanTitle, withAlbum: false)
            : null);
    if (exact != null) return exact;

    // 模糊搜索：先用「主干歌名 + 歌手」搜；港台/华语歌在 LRCLIB 里常存为「简体歌名 + 英文歌手」
    // 或「繁体歌名 + 中文歌手」，无命中时自动回退到「仅主干歌名」以及歌手常见英文别名检索，
    // 所有候选仍须通过 lyric_match 的标题 + 歌手（含别名）+ 时长三重打分校验。
    Future<List<Map<String, dynamic>>> search(
      String trackName, {
      String artistName = '',
    }) async {
      final uri = Uri.https('lrclib.net', '/api/search', {
        'track_name': trackName,
        if (artistName.isNotEmpty) 'artist_name': artistName,
      });
      final res = await _http.request('GET', uri);
      if (res.status != 200) return const [];
      final decoded = jsonDecode(res.bodyText);
      if (decoded is! List) return const [];
      return [
        for (final item in decoded)
          if (item is Map<String, dynamic> &&
              (asString(item['syncedLyrics']).trim().isNotEmpty ||
                  asString(item['plainLyrics']).trim().isNotEmpty))
            item,
      ];
    }

    LyricsCandidate describe(Map<String, dynamic> m) {
      final artist = asString(m['artistName']).trim();
      final durSec = m['duration'];
      final durMs = durSec is num ? (durSec * 1000).round() : 0;
      return LyricsCandidate(
        title: asString(m['trackName']),
        artists: artist.isEmpty ? const [] : [artist],
        album: asString(m['albumName']),
        durationMs: durMs,
      );
    }

    Map<String, dynamic>? pickBest(List<Map<String, dynamic>> items) {
      if (items.isEmpty) return null;
      final syncedHits = [
        for (final h in items)
          if (asString(h['syncedLyrics']).trim().isNotEmpty) h,
      ];
      return bestCandidate(syncedHits, query, describe) ??
          bestCandidate(items, query, describe);
    }

    final hits = await search(query.cleanTitle, artistName: query.artist);
    var best = pickBest(hits);
    if (best == null && needsCrossLanguageArtistFallback(query.artist)) {
      final titleOnly = await search(query.cleanTitle);
      best = pickBest(titleOnly);
      if (best == null) {
        for (final alias in artistSearchAliases(query.artist).take(2)) {
          final aliasHits = await search(query.cleanTitle, artistName: alias);
          best = pickBest(aliasHits);
          if (best != null) break;
        }
      }
    }
    return best == null ? null : _parseLrclibEntry(best);
  }

  Lyrics? _parseLrclibEntry(Map<String, dynamic> item) {
    final synced = asString(item['syncedLyrics']).trim();
    final plain = asString(item['plainLyrics']).trim();
    final text = synced.isNotEmpty ? synced : plain;
    if (text.isEmpty) return null;
    final parsed = parseLrc(
      text,
      source: 'online',
      provider: 'lrclib',
      providerName: 'LRCLIB',
    );
    return parsed.lines.isNotEmpty ? parsed : null;
  }

  @override
  Future<Map<String, dynamic>> call(
    String method, [
    Map<String, dynamic> args = const <String, dynamic>{},
  ]) async {
    switch (method) {
      case CoreMethods.appInfo:
        return {
          'name': isCloudConnected
              ? yxTr('音匣云端（Google Drive）')
              : yxTr('音匣网页端（本地 / 离线缓存）'),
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
        return {'path': store.localCoverUrlOf(asString(args['trackId']))};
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
        // 播放中每 5 秒上报一次进度：放慢到 60 秒批量刷一次 Drive，避免每听 10 分钟
        // 就堆出上百个零散 seg-*.yxs 拖慢下次打开速度。
        _scheduleFlush(delay: _playstateFlushDebounce);
        return res;

      default:
        throw CoreException(
          CoreErrorCodes.methodNotAllowed,
          yxTr('静态网页端不支持方法：{method}', {'method': method}),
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
    _flushDeadlineMs = 0;
    if (!_events.isClosed) await _events.close();
  }
}

class _PeerIngestPlan {
  const _PeerIngestPlan({
    required this.author,
    required this.initialCursor,
    required this.snapToFetch,
    required this.segsToFetch,
    required this.allOwnSegs,
    required this.allOwnSnaps,
    required this.maxPublished,
  });

  final String author;
  final int initialCursor;
  final DriveFileEntry? snapToFetch;
  final List<DriveFileEntry> segsToFetch;
  final List<DriveFileEntry> allOwnSegs;
  final List<DriveFileEntry> allOwnSnaps;
  final int maxPublished;
}

class _MailboxDownloadJob {
  const _MailboxDownloadJob({required this.author, required this.file});

  final String author;
  final DriveFileEntry file;
}
