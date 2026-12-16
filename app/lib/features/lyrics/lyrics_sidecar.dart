// 在线歌词「保存到歌曲旁边」（design.md §6.2「在线歌词」）：把一份歌词写回
// 同名 `.lrc`，之后它就是本地歌词了——离线可看、可以手改、跟着文件走。
//
// 只在桌面端给这个动作：手机上音乐目录多半没有写权限（SAF / MediaStore），
// 在线歌词本来就缓存在数据目录里，离线也看得到。
//
// 「改歌词」（§6.2）在桌面上写的也是这个文件：`writeLyricsBesideTrack` 是
// 原文版（用户改过的 LRC 文本），手机上那份存在 lyrics_edits.dart 里。
library;

import 'dart:convert';
import 'dart:io';

import 'package:yinxia/l10n/yx_l10n.dart';

import '../../core/models/library.dart';
import '../../core/models/lyrics.dart';
import '../../core/models/track.dart';
import '../../platform/yx_platform.dart';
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

/// 能不能往歌曲旁边写文件（「保存到歌曲旁边」、§6.2「改歌词」存哪儿）：
/// 只在桌面端。手机上音乐目录多半没有写权限（SAF / MediaStore），那里改过
/// 的歌词存在音匣自己的数据目录里（features/lyrics/lyrics_edits.dart）。
final canSaveLyricsBeside = !(YxPlatform.isAndroid || YxPlatform.isIOS);

/// 写到歌曲旁边，返回写好的文件。已存在且 [overwrite] 为 false 时抛
/// [LyricsSidecarExists]（本地那份哪怕只是纯文本歌词，也是用户的东西，
/// 不问一声不能盖）。别的失败（没权限、只读盘）原样抛 FileSystemException。
Future<File> saveLyricsBesideTrack({
  required Track track,
  required List<LibraryRoot> roots,
  required Lyrics lyrics,
  bool overwrite = false,
}) =>
    _writeBeside(track, roots, toLrcText(lyrics), overwrite);

/// [saveLyricsBesideTrack] 的「原文」版（§6.2「改歌词」）：写的是用户改过的
/// LRC 文本，不是从一份解析好的歌词重新拼出来的。规矩一样。
Future<File> writeLyricsBesideTrack({
  required Track track,
  required List<LibraryRoot> roots,
  required String text,
  bool overwrite = false,
}) =>
    _writeBeside(track, roots, text, overwrite);

/// 删掉歌曲旁边的 `.lrc`（§6.2「改歌词」的「删除歌词文件」）。只动这一个
/// 文件；歌的根不在 [roots] 里（刚被移除）或者是远程的时不碰任何东西，
/// 抛 UnsupportedError。
Future<void> deleteLyricsBesideTrack({
  required Track track,
  required List<LibraryRoot> roots,
}) async {
  final file = File(_sidecarOf(track, roots));
  if (await file.exists()) await file.delete();
}

/// 歌曲旁边那份 .lrc 的路径，顺带把关：根不在列表里时 [absoluteTrackPath]
/// 回的是相对路径，拿它去写 / 删就落到了进程的当前目录里——宁可不写。
String _sidecarOf(Track track, List<LibraryRoot> roots) {
  final root = roots.where((root) => root.id == track.rootId).firstOrNull;
  if (root == null) throw UnsupportedError(yxTr('找不到这首歌所在的音乐目录'));
  if (root.isRemote) throw UnsupportedError(yxTr('远程歌词只读'));
  return sidecarPathFor(absoluteTrackPath(track, roots));
}

Future<File> _writeBeside(
  Track track,
  List<LibraryRoot> roots,
  String text,
  bool overwrite,
) async {
  final file = File(_sidecarOf(track, roots));
  if (!overwrite && await file.exists()) throw LyricsSidecarExists(file.path);
  await file.writeAsString(text, encoding: utf8, flush: true);
  return file;
}
