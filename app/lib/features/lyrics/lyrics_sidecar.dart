// 在线歌词「保存到歌曲旁边」（design.md §6.2「在线歌词」）：把一份歌词写回
// 同名 `.lrc`，之后它就是本地歌词了——离线可看、可以手改、跟着文件走。
//
// 只在桌面端给这个动作：手机上音乐目录多半没有写权限（SAF / MediaStore），
// 在线歌词本来就缓存在数据目录里，离线也看得到。
library;

import 'dart:convert';
import 'dart:io';

import '../../core/models/library.dart';
import '../../core/models/lyrics.dart';
import '../../core/models/track.dart';
import '../library/data/library_repository.dart' show LibraryRepository;
import '../library/data/library_repository.dart' show absoluteTrackPath;
import '../sources/account_repository.dart';

/// 歌曲旁边已经有 `.lrc` 了。[saveLyricsBesideTrack] 默认不覆盖。
class LyricsSidecarExists implements Exception {
  LyricsSidecarExists(this.path);

  final String path;

  @override
  String toString() => 'LyricsSidecarExists: $path';
}

/// 和音频同目录同名、扩展名换成 `.lrc` 的路径。没有扩展名就直接加。
String sidecarPathFor(String audioPath) {
  final sep = audioPath.lastIndexOf(RegExp(r'[/\\]'));
  final dot = audioPath.lastIndexOf('.');
  return dot > sep ? '${audioPath.substring(0, dot)}.lrc' : '$audioPath.lrc';
}

/// §19.13：同名远程 LRC 只读，沿用核心的时间轴解析和一 MB 上限。
Future<Lyrics> readRemoteSidecar(LibraryRepository library,
    AccountRepository accounts, LibraryRoot root, Track track) async {
  final account = root.accountId;
  if (account == null || root.state != 'ready') return Lyrics.none;
  final provider = await accounts.providerFor(account);
  final base = root.locator ?? '';
  final path =
      sidecarPathFor(base.isEmpty ? track.path : '$base/${track.path}');
  final entry = await provider.stat(path);
  if (entry == null ||
      entry.isDir ||
      entry.size <= 0 ||
      entry.size > 1024 * 1024) {
    return Lyrics.none;
  }
  final text = utf8.decode(await provider.readRange(entry, 0, entry.size));
  return library.parseLyrics(text: text, source: 'sidecar');
}

/// 写到歌曲旁边，返回写好的文件。已存在且 [overwrite] 为 false 时抛
/// [LyricsSidecarExists]（本地那份哪怕只是纯文本歌词，也是用户的东西，
/// 不问一声不能盖）。别的失败（没权限、只读盘）原样抛 FileSystemException。
Future<File> saveLyricsBesideTrack({
  required Track track,
  required List<LibraryRoot> roots,
  required Lyrics lyrics,
  bool overwrite = false,
}) async {
  if (roots.any((root) => root.id == track.rootId && root.isRemote)) {
    throw UnsupportedError('远程歌词只读');
  }
  final file = File(sidecarPathFor(absoluteTrackPath(track, roots)));
  if (!overwrite && await file.exists()) throw LyricsSidecarExists(file.path);
  await file.writeAsString(toLrcText(lyrics), encoding: utf8, flush: true);
  return file;
}
