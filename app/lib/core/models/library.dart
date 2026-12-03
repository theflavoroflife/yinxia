// library.* 方法的返回类型（§4.2）：专辑/艺术家聚合、根目录、统计、目录树、
// 扫描状态。字段对应 core/src/ffi/handlers_library.cpp。
import 'json.dart';

/// `library.albums.query` 的一项。注意这是**聚合结果**而不是一张表：
/// 专辑在 §5.2 里没有自己的实体，身份就是 (albumArtist, album)。
class Album {
  const Album({
    required this.album,
    required this.albumArtist,
    required this.trackCount,
    required this.durationMs,
    required this.year,
    required this.coverId,
  });

  factory Album.fromJson(Map<String, dynamic> json) => Album(
        album: asString(json['album']),
        albumArtist: asString(json['albumArtist']),
        trackCount: asInt(json['trackCount']),
        durationMs: asInt(json['durationMs']),
        year: asIntOrNull(json['year']),
        coverId: asStringOrNull(json['coverId']),
      );

  final String album;
  final String albumArtist;
  final int trackCount;
  final int durationMs;

  /// 专辑里最早的那个年份（核心用 MIN(year)）。
  final int? year;

  /// 专辑里**任意一首**有封面的曲目的 coverId；全都没有时为 null。
  final String? coverId;

  @override
  String toString() => 'Album($albumArtist - $album)';
}

/// `library.artists.query` 的一项，同样是聚合而非实体。
class Artist {
  const Artist({
    required this.artist,
    required this.trackCount,
    required this.albumCount,
    required this.durationMs,
  });

  factory Artist.fromJson(Map<String, dynamic> json) => Artist(
        artist: asString(json['artist']),
        trackCount: asInt(json['trackCount']),
        albumCount: asInt(json['albumCount']),
        durationMs: asInt(json['durationMs']),
      );

  final String artist;
  final int trackCount;
  final int albumCount;
  final int durationMs;

  @override
  String toString() => 'Artist($artist)';
}

/// 一个被纳入曲库的目录（§5.2 roots 表）。
class LibraryRoot {
  const LibraryRoot({
    required this.id,
    required this.path,
    required this.enabled,
    required this.addedAt,
    required this.trackCount,
    this.kind = 'local',
    this.accountId,
    this.displayName,
    this.locator,
    this.priority = 10,
    this.syncEnabled = false,
    this.state = 'ready',
    this.lastScanAt = 0,
  });

  factory LibraryRoot.fromJson(Map<String, dynamic> json) => LibraryRoot(
        id: asString(json['id']),
        path: asString(json['path']),
        enabled: asBool(json['enabled'], true),
        addedAt: asInt(json['addedAt']),
        // §4.2 里这个字段就叫 count。
        trackCount: asInt(json['count']),
        kind: asString(json['kind'], 'local'),
        accountId: json['accountId'] as String?,
        displayName: json['displayName'] as String?,
        locator: json['locator'] as String?,
        priority: asInt(json['priority'], 10),
        syncEnabled: asBool(json['syncEnabled']),
        state: asString(json['state'], 'ready'),
        lastScanAt: asInt(json['lastScanAt']),
      );

  final String id;

  /// 绝对路径，原样来自用户选择的目录。
  final String path;

  /// 关掉的 root 不参与"扫描全部"，但曲目还在库里。
  final bool enabled;
  final int addedAt;

  /// 当前挂在这个 root 下、未删除的曲目数。
  final int trackCount;
  final String kind;
  final String? accountId;
  final String? displayName;
  final String? locator;
  final int priority;
  final bool syncEnabled;
  final String state;
  final int lastScanAt;
  bool get isRemote => kind != 'local';

  @override
  String toString() => 'LibraryRoot($id, $path)';
}

/// `library.stats` 的返回。
class LibraryStats {
  const LibraryStats({
    required this.tracks,
    required this.albums,
    required this.artists,
    required this.durationMs,
    required this.sizeBytes,
  });

  factory LibraryStats.fromJson(Map<String, dynamic> json) => LibraryStats(
        tracks: asInt(json['tracks']),
        albums: asInt(json['albums']),
        artists: asInt(json['artists']),
        durationMs: asInt(json['durationMs']),
        sizeBytes: asInt(json['sizeBytes']),
      );

  final int tracks;
  final int albums;
  final int artists;
  final int durationMs;
  final int sizeBytes;

  @override
  String toString() => 'LibraryStats($tracks tracks, $albums albums)';
}

/// `library.folders.query` 返回的目录树节点。
class FolderNode {
  const FolderNode({
    required this.name,
    required this.path,
    required this.trackCount,
    required this.children,
  });

  factory FolderNode.fromJson(Map<String, dynamic> json) => FolderNode(
        name: asString(json['name']),
        path: asString(json['path']),
        trackCount: asInt(json['trackCount']),
        children: asList(json['children'], FolderNode.fromJson),
      );

  /// 这一层的目录名。根节点是空串。
  final String name;

  /// 相对 root 的路径，根节点是空串。
  final String path;

  /// **只含直接挂在这一层的曲目**，不含子目录里的。要显示"含子目录共 N 首"
  /// 得自己递归加（见 [totalTrackCount]）。
  final int trackCount;
  final List<FolderNode> children;

  /// 含所有子目录的曲目数。
  int get totalTrackCount =>
      children.fold(trackCount, (sum, c) => sum + c.totalTrackCount);

  @override
  String toString() => 'FolderNode($path, $trackCount)';
}

/// `library.scan.status` 的返回（§6.1）。
class ScanStatus {
  const ScanStatus({
    required this.running,
    required this.state,
    required this.scanId,
    required this.total,
    required this.scanned,
    required this.currentFile,
    required this.added,
    required this.updated,
    required this.removed,
    required this.skipped,
    required this.skippedEncrypted,
    required this.needsMeta,
    required this.startedAt,
    required this.finishedAt,
    required this.error,
  });

  factory ScanStatus.fromJson(Map<String, dynamic> json) => ScanStatus(
        running: asBool(json['running']),
        state: asString(json['state']),
        scanId: asString(json['scanId']),
        total: asInt(json['total']),
        scanned: asInt(json['scanned']),
        currentFile: asString(json['currentFile']),
        added: asInt(json['added']),
        updated: asInt(json['updated']),
        removed: asInt(json['removed']),
        skipped: asInt(json['skipped']),
        skippedEncrypted: asInt(json['skippedEncrypted']),
        needsMeta: asInt(json['needsMeta']),
        startedAt: asInt(json['startedAt']),
        finishedAt: asInt(json['finishedAt']),
        error: asString(json['error']),
      );

  final bool running;

  /// `idle` / `running` / `done` / `cancelled` / `error`。
  final String state;
  final String scanId;

  /// 待处理文件总数。遍历阶段还没数完时是 0——这时候**别算百分比**，
  /// 否则会先显示一个跳动的假进度。
  final int total;
  final int scanned;
  final String currentFile;
  final int added;
  final int updated;
  final int removed;

  /// (size, mtime) 没变、直接跳过的。
  final int skipped;

  /// 加密/DRM 文件（§6.1）。
  final int skippedEncrypted;

  /// 入了库但标签没解析出来的，等待后续补齐。
  final int needsMeta;
  final int startedAt;
  final int finishedAt;

  /// 空串表示没出错。
  final String error;

  /// 0..1；[total] 还没数出来时返回 null，调用方该显示不确定进度条。
  double? get progress => total > 0 ? scanned / total : null;

  @override
  String toString() => 'ScanStatus($state, $scanned/$total)';
}
