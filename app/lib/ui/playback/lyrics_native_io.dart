// 歌词的原生那一支（design.md §6.2）：转出在线歌词、写回歌曲旁边、编辑器。
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/models/library.dart';
import '../../core/models/lyrics.dart';
import '../../core/models/track.dart';
import '../../features/library/data/library_repository.dart'
    show absoluteTrackPath;
import '../../features/lyrics/lyric_match.dart' show LyricsQuery;
import '../../features/lyrics/lyrics_sidecar.dart';
import '../../features/lyrics/providers.dart'
    show lyricsOnlineProvider, lyricsServiceProvider;

export '../../features/lyrics/lyrics_sidecar.dart' show canSaveLyricsBeside;
export '../../features/lyrics/providers.dart'
    show lyricsOnlineProvider, lyricsServiceProvider;
export 'lyrics_editor_page.dart' show showLyricsEditor;

/// 能在 App 里改歌词（§6.2「改歌词」）：播放页的「编辑歌词」、歌词区的「添加
/// 歌词」出不出来看它。
const lyricsEditorSupported = true;

/// 在线试听（没有曲库 trackId）的在线歌词查询：复用 [lyricsServiceProvider]（QQ 音乐 + LRCLIB）。
final streamLyricsProvider = FutureProvider.autoDispose.family<
    Lyrics,
    ({
      String title,
      String artist,
      String album,
      int durationMs,
    })>((ref, q) async {
  if (q.title.trim().isEmpty) return Lyrics.none;
  if (!ref.watch(lyricsOnlineProvider)) return Lyrics.none;
  try {
    final service = await ref.watch(lyricsServiceProvider.future);
    final query = LyricsQuery(
      title: q.title,
      artist: q.artist,
      album: q.album,
      durationMs: q.durationMs,
    );
    return await service.lookup(query) ?? Lyrics.none;
  } on Object {
    return Lyrics.none;
  }
});

/// 在线歌词「保存到歌曲旁边」里碰文件的那一段：歌曲旁边已经有一份 .lrc 的
/// 话先问一声（[confirmOverwrite]），再写回去。返回保存了没有——false 是用户
/// 选了不替换。
Future<bool> saveLyricsBeside({
  required Track track,
  required List<LibraryRoot> roots,
  required Lyrics lyrics,
  required Future<bool?> Function(String target) confirmOverwrite,
}) async {
  final target = sidecarPathFor(absoluteTrackPath(track, roots));
  var overwrite = false;
  if (await File(target).exists()) {
    overwrite = await confirmOverwrite(target) ?? false;
    if (!overwrite) return false;
  }
  await saveLyricsBesideTrack(
      track: track, roots: roots, lyrics: lyrics, overwrite: overwrite);
  return true;
}
