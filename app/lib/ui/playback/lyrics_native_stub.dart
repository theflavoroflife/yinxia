// 歌词的网页那一支（design.md §23.4）：在线歌词的开关关着、没有编辑器、不能往
// 歌曲旁边写文件。先占着名字，让开关文件两边一致、共用的代码（lyrics_view /
// player_page）在网页上编得过；会抛的那几个在网页上没有人调得到（按钮不出）。
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/models/library.dart';
import '../../core/models/lyrics.dart';
import '../../core/models/track.dart';
import '../../features/lyrics/lyric_match.dart' show LyricsQuery;
import '../../features/lyrics/online_lyrics.dart' show LyricsCandidateHit;

/// 网页上没有在线歌词搜索（§23.4）：开关关着，歌词区不出「网上也没找到」
/// 「重新搜索」「选择歌词」。
final lyricsOnlineProvider = Provider<bool>((ref) => false);

/// 网页上没有在线歌词服务：开关关着，没有人会等它。
final lyricsServiceProvider = FutureProvider<OnlineLyricsService>(
    (ref) async => throw UnsupportedError('网页上没有在线歌词搜索（design.md §23.4）'));

/// 网页上没有在线试听歌词搜索：恒返回空歌词。
final streamLyricsProvider = FutureProvider.autoDispose.family<
    Lyrics,
    ({
      String title,
      String artist,
      String album,
      int durationMs,
    })>((ref, q) async => Lyrics.none);

/// 网页上不能往歌曲旁边写文件（歌曲在电脑上，浏览器只经服务读）。
const canSaveLyricsBeside = false;

/// 网页上没有改歌词（§23.4）。
const lyricsEditorSupported = false;

Never showLyricsEditor(BuildContext context, WidgetRef ref, String trackId) =>
    throw UnsupportedError('网页上没有改歌词（design.md §23.4）');

Future<bool> saveLyricsBeside({
  required Track track,
  required List<LibraryRoot> roots,
  required Lyrics lyrics,
  required Future<bool?> Function(String target) confirmOverwrite,
}) async =>
    throw UnsupportedError('网页上不能把歌词保存到歌曲旁边（design.md §23.4）');

/// [OnlineLyricsService] 的网页替身：共用代码（lyrics_view.dart 的「重新搜索」
/// 「换一条」）按这个类型调 lookup / forget / candidates / choose，所以方法
/// 签名照原生那一份（features/lyrics/lyrics_service.dart）写；不用那一个的
/// 原因是它为了磁盘缓存一路 import 到 dart:io。开关关着，这里的方法不会被
/// 调到，都给空结果。
class OnlineLyricsService {
  Future<Lyrics?> lookup(LyricsQuery query, {bool refresh = false}) async =>
      null;

  Future<void> forget(LyricsQuery query) async {}

  Future<List<LyricsCandidateHit>> candidates(LyricsQuery query) async =>
      const [];

  Future<Lyrics?> choose(LyricsQuery query, LyricsCandidateHit hit) async =>
      null;
}
