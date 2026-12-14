// 播放页歌词的原生那一支（design.md §6.2）：改过的 → 本地 → 在线歌词。
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../core/models/lyrics.dart';
import '../core/models/track.dart';
import '../features/library/providers.dart';
import '../features/lyrics/lyric_match.dart' show LyricsQuery;
import '../features/lyrics/lyrics_edits.dart' show lyricsEditStoreProvider;
import '../features/lyrics/lyrics_sidecar.dart';
import '../features/lyrics/providers.dart'
    show lyricsOnlineProvider, lyricsServiceProvider;
import '../features/sources/providers.dart' show accountRepositoryProvider;

/// 播放页的歌词（§6.2）。按 trackId 缓存在 provider 里：播放页开着时
/// 进度 tick 不会重查，关页（autoDispose）再开才重新读文件。
///
/// 在 App 里改过的那份（§6.2「改歌词」，features/lyrics/lyrics_edits.dart
/// 的覆盖层）排在最前。其次是本地：同名 .lrc / 内嵌歌词带时间轴就用它。
/// 本地没有、或只有不带时间轴的纯文本，而且在线歌词开着（§6.2「在线
/// 歌词」），再拿歌名 / 歌手去网上找；网上也没有就还是本地那一份（可能
/// 是空）。在线这条路上的任何失败都退回本地——锦上添花的功能不该让播放页
/// 报错。
final lyricsProvider =
    FutureProvider.autoDispose.family<Lyrics, String>((ref, trackId) async {
  // ref 只在第一个 await 之前用：autoDispose 的 provider 可能在等 IO 的
  // 时候已经被放掉了，那之后再碰 ref 是错的。
  final repo = ref.watch(libraryRepositoryProvider);
  final service = ref.watch(lyricsOnlineProvider)
      ? ref.watch(lyricsServiceProvider.future)
      : null;
  // 在 App 里改过的那一份（§6.2「改歌词」）。先等数据目录定下来（app.info，
  // 和在线歌词的缓存同根）：不等的话它一到位这个 provider 就要重来一遍，
  // 正在找的在线歌词白找一次。
  final store = ref.watch(lyricsEditStoreProvider.future);
  final container = ref.container;
  final edited = await (await store).read(trackId);
  if (edited != null) {
    try {
      final lyrics = await repo.parseLyrics(text: edited, source: 'edit');
      if (!lyrics.isEmpty) return lyrics;
    } on Object {
      // 存着的那份解不出歌词（保存时验过，几乎不可能）：当没有。
    }
  }
  var local = await repo.lyrics(trackId);
  Track? track;
  if (local.isEmpty) {
    try {
      final current = track = await repo.getTrack(trackId);
      final root = (await repo.roots())
          .where((root) => root.id == current.rootId && root.isRemote)
          .firstOrNull;
      if (root != null) {
        final accounts = container.read(accountRepositoryProvider);
        local = await readRemoteSidecar(repo, accounts, root, current);
      }
    } on Object {
      // 远程歌词失败后仍可查在线歌词。
    }
  }
  if (local.synced || service == null) return local;
  try {
    final current = track ?? await repo.getTrack(trackId);
    final online = await (await service).lookup(LyricsQuery.of(current));
    return online ?? local;
  } on Object {
    return local;
  }
});
