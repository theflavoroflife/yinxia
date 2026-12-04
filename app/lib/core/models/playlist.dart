// playlist.* / favorite.* / history.* / playstate.* 的返回类型（§4.2）。
// 字段对应 core/src/ffi/handlers_playlist.cpp 与 handlers_playback.cpp。
import 'json.dart';

/// 一个歌单（§5.2 playlists 表）。
class Playlist {
  const Playlist({
    required this.id,
    required this.name,
    required this.sortKey,
    required this.createdAt,
    required this.rev,
    required this.updatedAt,
    required this.deviceId,
    required this.deletedAt,
    this.localOnly = false,
  });

  factory Playlist.fromJson(Map<String, dynamic> json) => Playlist(
        id: asString(json['id']),
        name: asString(json['name']),
        sortKey: asString(json['sortKey']),
        createdAt: asInt(json['createdAt']),
        rev: asInt(json['rev']),
        updatedAt: asInt(json['updatedAt']),
        deviceId: asString(json['deviceId']),
        deletedAt: asIntOrNull(json['deletedAt']),
        localOnly: asBool(json['localOnly']),
      );

  final String id;
  final String name;

  /// §5.3 的分数索引。歌单之间的先后顺序按它的**字典序**排，不是数值序。
  final String sortKey;
  final int createdAt;
  final int rev;
  final int updatedAt;

  /// 最后改动它的设备（§7 同步用）。
  final String deviceId;
  final int? deletedAt;

  /// 仅本机（design.md §19.11 / D12）：不发布、也不接收任何变更。别的设备上
  /// 若本来有这个歌单，它们各留一份副本，从此不再合并。
  final bool localOnly;

  @override
  String toString() => 'Playlist($id, $name)';
}

/// 歌单里的一条。[trackId] 和 [trackRef] 互斥：本地曲目用前者，
/// 还没下载下来的在线曲目用后者（§6.4）。
class PlaylistItem {
  const PlaylistItem({
    required this.id,
    required this.playlistId,
    required this.trackId,
    required this.trackRef,
    required this.sortKey,
    required this.addedAt,
    required this.rev,
    required this.updatedAt,
    required this.deviceId,
    required this.deletedAt,
  });

  factory PlaylistItem.fromJson(Map<String, dynamic> json) => PlaylistItem(
        id: asString(json['id']),
        playlistId: asString(json['playlistId']),
        trackId: asStringOrNull(json['trackId']),
        trackRef: asStringOrNull(json['trackRef']),
        sortKey: asString(json['sortKey']),
        addedAt: asInt(json['addedAt']),
        rev: asInt(json['rev']),
        updatedAt: asInt(json['updatedAt']),
        deviceId: asString(json['deviceId']),
        deletedAt: asIntOrNull(json['deletedAt']),
      );

  /// 条目自己的 id，**不是**曲目 id。移动/删除都用它。
  final String id;
  final String playlistId;
  final String? trackId;

  /// `source:remoteId` 形式的在线曲目引用。
  final String? trackRef;

  /// §5.3 的分数索引，决定条目在歌单里的位置。
  final String sortKey;
  final int addedAt;
  final int rev;
  final int updatedAt;
  final String deviceId;
  final int? deletedAt;

  @override
  String toString() => 'PlaylistItem($id, ${trackId ?? trackRef})';
}

/// 一条收藏（§5.2 favorites 表）。主键是 trackId，所以没有单独的 id。
class Favorite {
  const Favorite({
    required this.trackId,
    required this.trackRef,
    required this.addedAt,
    required this.rev,
    required this.updatedAt,
    required this.deviceId,
  });

  factory Favorite.fromJson(Map<String, dynamic> json) => Favorite(
        trackId: asString(json['trackId']),
        trackRef: asStringOrNull(json['trackRef']),
        addedAt: asInt(json['addedAt']),
        rev: asInt(json['rev']),
        updatedAt: asInt(json['updatedAt']),
        deviceId: asString(json['deviceId']),
      );

  final String trackId;
  final String? trackRef;
  final int addedAt;
  final int rev;
  final int updatedAt;
  final String deviceId;

  @override
  String toString() => 'Favorite($trackId)';
}

/// 一条播放记录（§5.2 play_history）。这张表**不写 change_log**，所以没有 rev。
///
/// 注意 [id] 是 int，和本文件里其它类型的 String id 不一样：play_history
/// 只在本机追加、从不参与同步，主键就用了 SQLite 的自增 rowid（§5.2 表格里
/// 这一行写的是"自增"），没必要为它生成 UUID。
class HistoryEntry {
  const HistoryEntry({
    required this.id,
    required this.trackId,
    required this.trackRef,
    required this.playedAt,
    required this.positionMs,
    required this.deviceId,
  });

  factory HistoryEntry.fromJson(Map<String, dynamic> json) => HistoryEntry(
        id: asInt(json['id']),
        trackId: asStringOrNull(json['trackId']),
        trackRef: asStringOrNull(json['trackRef']),
        playedAt: asInt(json['playedAt']),
        positionMs: asInt(json['positionMs']),
        deviceId: asString(json['deviceId']),
      );

  final int id;
  final String? trackId;
  final String? trackRef;
  final int playedAt;

  /// 这次播放停在哪儿。用于"继续播放"和判断是否算一次完整播放。
  final int positionMs;
  final String deviceId;

  @override
  String toString() => 'HistoryEntry($id, $trackId @$positionMs)';
}

/// `playstate.get` 的返回：某首歌上次播到哪儿。
/// 从没播过时 [positionMs] 为 0、[updatedAt] 为 null。
class PlayState {
  const PlayState({required this.positionMs, required this.updatedAt});

  factory PlayState.fromJson(Map<String, dynamic> json) => PlayState(
        positionMs: asInt(json['positionMs']),
        updatedAt: asIntOrNull(json['updatedAt']),
      );

  final int positionMs;
  final int? updatedAt;

  /// 有没有记录过。注意不能用 `positionMs > 0` 代替：从头听过一遍、
  /// 位置被重置回 0 的曲目同样是"有记录"。
  bool get hasRecord => updatedAt != null;

  @override
  String toString() => 'PlayState($positionMs, $updatedAt)';
}
