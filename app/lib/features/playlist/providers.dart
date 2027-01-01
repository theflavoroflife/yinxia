// §15.6：PlaylistRepository（playlist.* / favorite.*）的 Riverpod 层。
// 和 library/providers.dart 的关键差别：这组 FFI 方法**不发事件**（§4.3 的
// 事件表里没有 playlist.*/favorite.*），所以「改动后自动刷新」不成立，
// 各页面在 mutation 之后显式 invalidate 对应 provider。
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/models/playlist.dart';
import '../../../core/models/track.dart';
import '../library/providers.dart'
    show coreClientProvider, libraryChangedProvider, libraryRepositoryProvider;
import '../sync/sync_trigger_provider.dart';
import 'data/playlist_repository.dart';

final playlistRepositoryProvider = Provider<PlaylistRepository>(
  // 改完资料顺手戳一下同步触发器（design.md §19.2 #12）。触发器经开关文件拿
  // （网页上是没人接的那一个，空转）；sync/providers.dart 这边也 import 了本文件
  // （L2 要 playlistRepositoryProvider），两个库互相引用在 Dart 里没问题——
  // provider 都是惰性求值的顶层变量。
  (ref) => PlaylistRepository(ref.watch(coreClientProvider),
      onLocalChange: () => ref.read(syncTriggerProvider).bump()),
);

/// 收藏的曲目 id 集合。歌曲列表的红心列靠它判断点亮状态。
/// limit 500：收藏列表本身没有分页 UI，超了也只是列表截断，先够用。
/// 监听 libraryChangedProvider：删歌 / 移除目录后自动同步更新。
final favoriteIdsProvider =
    FutureProvider.autoDispose<Set<String>>((ref) async {
  ref.watch(libraryChangedProvider);
  final page =
      await ref.watch(playlistRepositoryProvider).favorites(limit: 500);
  return {for (final f in page.items) f.trackId};
});

/// 批量查「我喜欢的」曲目，按收藏时间倒序，只展示可解析的本地曲目。
final favoriteTracksProvider =
    FutureProvider.autoDispose<List<Track>>((ref) async {
  ref.watch(libraryChangedProvider);
  final library = ref.watch(libraryRepositoryProvider);
  final favorites =
      await ref.watch(playlistRepositoryProvider).favorites(limit: 500);
  final ids = favorites.items.map((favorite) => favorite.trackId);
  final tracks = await library.getTracksById(ids);
  return [
    for (final id in ids)
      if (tracks[id] case final track?) track
  ];
});

/// 歌单列表。
final playlistsProvider = FutureProvider.autoDispose<List<Playlist>>((ref) {
  ref.watch(libraryChangedProvider);
  return ref.watch(playlistRepositoryProvider).list();
});

/// 歌单内容（条目，已按 sortKey 排好）。family 参数是歌单 id。
final playlistItemsProvider =
    FutureProvider.autoDispose.family<List<PlaylistItem>, String>((ref, id) {
  return ref.watch(playlistRepositoryProvider).items(id);
});

typedef PlaylistTrackRow = ({PlaylistItem item, Track? track});

/// 把歌单条目与批量查询结果绑在同一份快照上，保留在线或缺失条目的位置。
/// 监听 libraryChangedProvider：删歌 / 移除目录后自动刷新真实可见曲目数。
final playlistTrackRowsProvider =
    FutureProvider.autoDispose.family<List<PlaylistTrackRow>, String>((
  ref,
  id,
) async {
  ref.watch(libraryChangedProvider);
  final library = ref.watch(libraryRepositoryProvider);
  final items = await ref.watch(playlistItemsProvider(id).future);
  final tracks = await library.getTracksById(
    items.map((item) => item.trackId).nonNulls,
  );
  return [for (final item in items) (item: item, track: tracks[item.trackId])];
});
