// 播放页歌词的网页那一支（design.md §23.4）：只要核心给的那一份——同名 .lrc /
// 内嵌，经 WebCoreClient 问电脑上的核心（文件在电脑上，浏览器不碰）。没有
// 「改过的那份」（存在电脑的数据目录里）、没有在线搜索（§23.4：在线歌词不在
// 网页上做；以后要做得由网页服务代搜）。
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../core/models/lyrics.dart';
import '../features/library/providers.dart';

final lyricsProvider =
    FutureProvider.autoDispose.family<Lyrics, String>((ref, trackId) async {
  // ref 只在第一个 await 之前用：autoDispose 的 provider 可能在等回应的
  // 时候已经被放掉了，那之后再碰 ref 是错的。
  return await ref.watch(libraryRepositoryProvider).lyrics(trackId);
});
