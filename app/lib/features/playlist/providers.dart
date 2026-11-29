// §15.6：PlaylistRepository（playlist.* / favorite.*）的 Riverpod 层。
// 和 library/providers.dart 的关键差别：这组 FFI 方法**不发事件**（§4.3 的
// 事件表里没有 playlist.*/favorite.*），所以「改动后自动刷新」不成立，
// 各页面在 mutation 之后显式 invalidate 对应 provider。
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/models/playlist.dart';
import '../../../core/models/track.dart';
import '../library/providers.dart'
    show coreClientProvider, libraryRepositoryProvider;
import 'data/playlist_repository.dart';

final playlistRepositoryProvider = Provider<PlaylistRepository>(
  (ref) => PlaylistRepository(ref.watch(coreClientProvider)),
);

/// 收藏的曲目 id 集合。歌曲列表的红心列靠它判断点亮状态。
/// limit 500：收藏列表本身没有分页 UI，超了也只是列表截断，先够用。
final favoriteIdsProvider = FutureProvider.autoDispose<Set<String>>((ref) async {
  final page = await ref.watch(playlistRepositoryProvider).favorites(limit: 500);
  return {for (final f in page.items) f.trackId};
});

/// 我喜欢的页面的曲目（核心按收藏时间倒序返回）。Favorite 只有 trackId，
/// 曲目详情得逐首 tracks.get——CoreClient 本来就是串行队列（§15.2），
/// 这里逐个 await 只是把请求排进同一条队，不会打爆核心。
final favoriteTracksProvider =
    FutureProvider.autoDispose<List<Track>>((ref) async {
  final favorites = await ref.watch(playlistRepositoryProvider).favorites(limit: 500);
  final library = ref.watch(libraryRepositoryProvider);
  final tracks = <Track>[];
  for (final f in favorites.items) {
    // 收藏的在线曲目（trackRef）在 M5 之前取不到本地 Track，跳过而不是
    // 让整页红——那是 M5「下载后入库」的链路。
    if (f.trackId.isEmpty) continue;
    try {
      tracks.add(await library.getTrack(f.trackId));
    } on Object {
      // 曲目被删了但收藏还在（removeRoot 的保留曲目分支）。跳过。
    }
  }
  return tracks;
});

/// 歌单列表。
final playlistsProvider = FutureProvider.autoDispose<List<Playlist>>((ref) {
  return ref.watch(playlistRepositoryProvider).list();
});

/// 歌单内容（条目，已按 sortKey 排好）。family 参数是歌单 id。
final playlistItemsProvider =
    FutureProvider.autoDispose.family<List<PlaylistItem>, String>((ref, id) {
  return ref.watch(playlistRepositoryProvider).items(id);
});
