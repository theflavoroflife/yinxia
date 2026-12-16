// 在 App 里改歌词（design.md §6.2「改歌词」）：改过的那份存在哪、怎么读回来。
//
//   · 桌面上的本机曲目：直接写回歌曲旁边的同名 .lrc（lyrics_sidecar.dart 的
//     `writeLyricsBesideTrack`）——和「保存到歌曲旁边」是同一个文件，之后它
//     就是本地歌词，离线可看、跟着文件走。
//   · 其余（手机 / 平板、远程音乐源上的曲目、那个目录写不进去）：存进音匣
//     自己的数据目录 `<数据目录>/lyrics/edits/<曲目 id>.lrc`（下面叫「覆盖
//     层」），用户改过的原文一个字不动地放着。读歌词时它排在最前
//     （playback/player_providers.dart 的 lyricsProvider），盖过本地 .lrc、
//     内嵌歌词和在线歌词。
//
// 覆盖层只在这台设备上、不进备份也不同步（和在线歌词的缓存一个待遇）。想
// 回到本来的歌词：删掉这一份。
library;

import 'dart:convert';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:yinxia/l10n/yx_l10n.dart';

import '../../core/atomic_file.dart' show renameOver;
import '../../core/models/json.dart' show asString;
import '../../core/models/library.dart';
import '../../core/models/lyrics.dart';
import '../../core/models/track.dart';
import '../../platform/yx_platform.dart';
import '../library/data/library_repository.dart'
    show LibraryRepository, absoluteTrackPath;
import '../settings/providers.dart' show appInfoProvider;
import 'lyrics_sidecar.dart'
    show canSaveLyricsBeside, sidecarPathFor, writeLyricsBesideTrack;

/// 一份歌词文本的上限，和核心读 `.lrc` 的上限（`kMaxLyricsFileBytes`）一样。
/// 超过的存不了——存了核心也读不回歌曲旁边的那一份。
const kMaxLyricsTextBytes = 1024 * 1024;

/// 改过的歌词存到哪。
enum LyricsEditTarget {
  /// 歌曲旁边的同名 .lrc（桌面上的本机曲目）。
  beside,

  /// 音匣的数据目录（手机 / 平板、远程音乐源上的曲目）。
  inAppData,
}

/// 打开编辑器时要的东西。
class LyricsEditStart {
  const LyricsEditStart({
    required this.text,
    required this.target,
    this.hasFile = false,
    this.fromFile = false,
    this.hasOverlay = false,
  });

  /// 文本框里的初始文本。
  final String text;

  final LyricsEditTarget target;

  /// 歌曲旁边已经有 .lrc（桌面上才有意义）。
  final bool hasFile;

  /// 初始文本就是歌曲旁边那份 .lrc 的原文：保存时直接改它，不用问。
  final bool fromFile;

  /// 音匣里已经存着这首歌改过的歌词。
  final bool hasOverlay;
}

/// 保存没成的原因，原样显示给用户。
class LyricsEditRejected implements Exception {
  const LyricsEditRejected(this.message);

  final String message;

  @override
  String toString() => 'LyricsEditRejected: $message';
}

/// 一次保存最后存到了哪（给提示用）。
enum LyricsEditSaved { beside, inAppData }

/// 覆盖层：`<数据目录>/lyrics/edits/<曲目 id>.lrc`，一首歌一个文件。
class LyricsEditStore {
  const LyricsEditStore(this.dir);

  /// 数据目录拿不到时的空实现：读不到、删不掉，写会报错——不装作存上了。
  static const disabled = LyricsEditStore('');

  final String dir;

  bool get enabled => dir.isNotEmpty;

  /// 曲目 id 是核心给的 UUID，本来就能当文件名；碰上别的字符（用例里的假
  /// id）换成 `_`，路径分隔符之类绝不拼进去。
  static String fileNameOf(String trackId) =>
      trackId.replaceAll(RegExp(r'[^A-Za-z0-9_-]'), '_');

  File _fileOf(String trackId) =>
      File('$dir${YxPlatform.pathSeparator}${fileNameOf(trackId)}.lrc');

  /// 这首歌改过的原文；没有、太大或者这里存不了，回 null。
  Future<String?> read(String trackId) async {
    if (!enabled) return null;
    try {
      final file = _fileOf(trackId);
      if (!await file.exists() || await file.length() > kMaxLyricsTextBytes) {
        return null;
      }
      return await file.readAsString(encoding: utf8);
    } on Object {
      return null; // 读不了当没有：本来的歌词还在。
    }
  }

  Future<void> write(String trackId, String text) async {
    if (!enabled) throw StateError(yxTr('数据目录不可用，存不了改过的歌词'));
    final file = _fileOf(trackId);
    await file.parent.create(recursive: true);
    // 临时文件 + 改名（core/atomic_file.dart）：断电不留半截文件。
    final tmp = File('${file.path}.tmp');
    await tmp.writeAsString(text, encoding: utf8, flush: true);
    await renameOver(tmp, file);
  }

  Future<void> remove(String trackId) async {
    if (!enabled) return;
    final file = _fileOf(trackId);
    if (await file.exists()) await file.delete();
  }
}

/// 覆盖层所在的目录（数据目录问核心的 app.info，和在线歌词的缓存同根）。
/// 拿不到（核心没起来、用例里没接核心）给 [LyricsEditStore.disabled]。
final lyricsEditStoreProvider = FutureProvider<LyricsEditStore>((ref) async {
  try {
    final info = await ref.watch(appInfoProvider.future);
    final dataDir = asString(info['dataDir']);
    if (dataDir.isEmpty) return LyricsEditStore.disabled;
    return LyricsEditStore(
      '$dataDir${YxPlatform.pathSeparator}lyrics${YxPlatform.pathSeparator}edits',
    );
  } on Object {
    return LyricsEditStore.disabled;
  }
});

/// 这首歌改过的歌词该存哪：桌面上、根在列表里、不是远程的 → 歌曲旁边；
/// 其余 → 音匣里。
LyricsEditTarget lyricsEditTargetFor(Track track, List<LibraryRoot> roots) {
  final root = roots.where((root) => root.id == track.rootId).firstOrNull;
  final beside = canSaveLyricsBeside && root != null && !root.isRemote;
  return beside ? LyricsEditTarget.beside : LyricsEditTarget.inAppData;
}

/// 打开编辑器：定下初始文本和存哪儿（[target] 用 [lyricsEditTargetFor]）。
///
/// 初始文本按「离用户手改的那份最近」排：
///   1. 覆盖层里已经有一份 → 它的原文；
///   2. 歌曲旁边有 .lrc、而且文本框里装得下（UTF-8）→ 文件原文。核心解析
///      时不留 `[ti:]` `[ar:]` `[offset:]` 这些标签，重新拼出来会丢，所以
///      能用原文就用原文；
///   3. 现在显示的那份歌词重新拼成 LRC（内嵌歌词、在线歌词、非 UTF-8 的
///      .lrc——GBK 的那份不进文本框，免得改完存成乱码）；
///   4. 都没有 → 空白。
Future<LyricsEditStart> loadLyricsEdit({
  required Track track,
  required List<LibraryRoot> roots,
  required Lyrics current,
  required LyricsEditStore store,
  required LyricsEditTarget target,
}) async {
  final overlay = _normalize(await store.read(track.id));
  String? fromFile;
  var hasFile = false;
  if (target == LyricsEditTarget.beside) {
    final file = File(sidecarPathFor(absoluteTrackPath(track, roots)));
    hasFile = await file.exists();
    if (overlay == null && hasFile) fromFile = await _readUtf8(file);
  }
  return LyricsEditStart(
    text: overlay ?? fromFile ?? (current.isEmpty ? '' : toLrcText(current)),
    target: target,
    hasFile: hasFile,
    fromFile: fromFile != null,
    hasOverlay: overlay != null,
  );
}

/// 保存用户改过的 [text]。先过一遍核心的解析：空的、一行歌词都解不出来的
/// 不收（抛 [LyricsEditRejected]，原因给用户看）。
///
/// [target] 是 beside 时写歌曲旁边的 .lrc（已有一份、而文本框里的不是从它
/// 来的，调用方先问过用户再把 [overwrite] 设成 true）；目录写不进去
/// （只读、盘没插着）时退而存进覆盖层，返回值说明最后存到了哪。
Future<LyricsEditSaved> saveLyricsEdit({
  required Track track,
  required List<LibraryRoot> roots,
  required LibraryRepository repo,
  required LyricsEditStore store,
  required LyricsEditTarget target,
  required String text,
  bool overwrite = false,
}) async {
  final trimmed = text.trim();
  if (trimmed.isEmpty) throw LyricsEditRejected(yxTr('歌词是空的，没有保存。'));
  if (utf8.encode(trimmed).length > kMaxLyricsTextBytes) {
    throw LyricsEditRejected(yxTr('这份歌词太长了（超过 1 MB），没有保存。'));
  }
  if ((await repo.parseLyrics(text: trimmed)).isEmpty) {
    // 解析器把纯文字行也算歌词（不同步），所以走到这里的是只有 [ti:] 之类
    // 标签、没有歌词内容的文本。
    throw LyricsEditRejected(
      yxTr('这里面没有歌词内容（只有标题之类的标签）。每行写一句歌词，想跟着滚动'
          '就在开头加上时间，例如 [01:23.45]这句歌词'),
    );
  }
  if (target == LyricsEditTarget.beside) {
    try {
      await writeLyricsBesideTrack(
          track: track, roots: roots, text: trimmed, overwrite: overwrite);
      // 歌曲旁边这份现在是最新的：以前目录写不进去时存进覆盖层的那一份
      // 去掉，免得它盖住文件。
      await store.remove(track.id);
      return LyricsEditSaved.beside;
    } on FileSystemException {
      // 写不进去：存进音匣里。
    } on UnsupportedError {
      // 根刚被移除 / 远程的：同上。
    }
  }
  await store.write(track.id, trimmed);
  return LyricsEditSaved.inAppData;
}

/// 丢掉覆盖层里的那一份，回到本来的歌词（.lrc / 内嵌 / 在线）。
Future<void> revertLyricsEdit(LyricsEditStore store, String trackId) =>
    store.remove(trackId);

/// 去掉 BOM、统一换行：文本框里只认 `\n`。
String? _normalize(String? text) {
  if (text == null) return null;
  final unified = text.replaceAll('\r\n', '\n').replaceAll('\r', '\n');
  // BOM（U+FEFF）用码点写：源码里直接放这个字符看不见，diff 里也认不出。
  final body = unified.startsWith(String.fromCharCode(0xfeff))
      ? unified.substring(1)
      : unified;
  return body;
}

/// 读一份 `.lrc` 的原文；没有、太大、或者不是 UTF-8（GBK、带 BOM 的
/// UTF-16 都算）回 null。
Future<String?> _readUtf8(File file) async {
  try {
    if (!await file.exists() || await file.length() > kMaxLyricsTextBytes) {
      return null;
    }
    return _normalize(utf8.decode(await file.readAsBytes()));
  } on Object {
    return null;
  }
}
