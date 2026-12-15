// 播放页歌词的网页那一支（design.md §23.4）：向电脑上的网页服务要
// `GET /api/lyrics/{id}`——服务端按和桌面一样的顺序找（电脑上改过的、内嵌 /
// 同名 .lrc、在线搜索），所以网页上看到的歌词和电脑上是同一份。浏览器这边不找
// 歌词、不缓存（文件都在电脑上）。
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../core/models/lyrics.dart';
import '../core/web/web_core_client.dart';
import '../features/library/providers.dart';

final lyricsProvider =
    FutureProvider.autoDispose.family<Lyrics, String>((ref, trackId) async {
  // ref 只在第一个 await 之前用：autoDispose 的 provider 可能在等回应的
  // 时候已经被放掉了，那之后再碰 ref 是错的。
  final core = ref.watch(coreClientProvider);
  // 电脑网页服务（WebCoreClient）或静态云端模式（DriveWebCoreClient）都走这里。
  if (core is WebLyricsClient) {
    return await (core as WebLyricsClient).lyrics(trackId) ?? Lyrics.none;
  }
  return await ref.watch(libraryRepositoryProvider).lyrics(trackId);
});
