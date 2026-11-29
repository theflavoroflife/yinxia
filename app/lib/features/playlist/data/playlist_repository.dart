// playlist.* / favorite.* 的 Repository（§4.2 M4）。结构同 LibraryRepository。
import '../../../core/ffi/core_client.dart';
import '../../../core/ffi/core_methods.dart';
import '../../../core/models/playlist.dart';
import '../../../core/models/track.dart';

class PlaylistRepository {
  PlaylistRepository(this._core);
  final CoreClient _core;

  Future<List<Playlist>> list() async {
    final data = await _core.call(CoreMethods.playlistList);
    return [
      for (final e in (data['items'] as List? ?? const []))
        if (e is Map<String, dynamic>) Playlist.fromJson(e),
    ];
  }

  Future<String> create(String name) async {
    final data = await _core.call(CoreMethods.playlistCreate, {'name': name});
    return data['id'] as String;
  }

  Future<void> rename(String id, String name) async {
    await _core.call(CoreMethods.playlistRename, {'id': id, 'name': name});
  }

  Future<void> delete(String id) async {
    await _core.call(CoreMethods.playlistDelete, {'id': id});
  }

  /// 歌单内容，已按 sortKey 排好。
  Future<List<PlaylistItem>> items(String id) async {
    final data = await _core.call(CoreMethods.playlistItems, {'id': id});
    return [
      for (final e in (data['items'] as List? ?? const []))
        if (e is Map<String, dynamic>) PlaylistItem.fromJson(e),
    ];
  }

  /// 往歌单里加曲目，返回新建条目的 id（顺序和 [trackIds] 一致）。
  /// [after] 是**条目 id**，表示插在它后面；省略则追加到末尾。
  Future<List<String>> addItems(
    String id,
    List<String> trackIds, {
    String? after,
  }) async {
    final data = await _core.call(CoreMethods.playlistAddItems, {
      'id': id,
      'trackIds': trackIds,
      if (after != null) 'after': after,
    });
    return [
      for (final e in (data['itemIds'] as List? ?? const []))
        if (e is String) e,
    ];
  }

  /// 移除条目，返回实际移除的条数（传进来的 id 可能已经不在了）。
  /// [itemIds] 是条目 id，不是曲目 id。
  Future<int> removeItems(String id, List<String> itemIds) async {
    final data = await _core.call(CoreMethods.playlistRemoveItems, {
      'id': id,
      'itemIds': itemIds,
    });
    return data['removed'] as int? ?? 0;
  }

  /// 把一个条目挪到 [beforeItemId] 之前或 [afterItemId] 之后，返回它的新
  /// sortKey（§5.3 的分数索引）。两个都不给表示挪到末尾。
  Future<String> moveItem(
    String id,
    String itemId, {
    String? beforeItemId,
    String? afterItemId,
  }) async {
    final data = await _core.call(CoreMethods.playlistMoveItem, {
      'id': id,
      'itemId': itemId,
      if (beforeItemId != null) 'beforeItemId': beforeItemId,
      if (afterItemId != null) 'afterItemId': afterItemId,
    });
    return data['sortKey'] as String;
  }

  // —— 收藏 ——

  /// 设置/取消收藏，返回设置后的值。重复设置同一个值是幂等的。
  Future<bool> setFavorite(String trackId, bool value) async {
    final data = await _core.call(CoreMethods.favoriteSet, {
      'trackId': trackId,
      'value': value,
    });
    return data['value'] == true;
  }

  Future<Page<Favorite>> favorites({int offset = 0, int limit = 200}) async {
    final data = await _core.call(CoreMethods.favoriteList, {
      'offset': offset,
      'limit': limit,
    });
    return Page.fromJson(data, Favorite.fromJson);
  }
}
