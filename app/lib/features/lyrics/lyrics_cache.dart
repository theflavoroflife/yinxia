// 在线歌词的磁盘缓存（design.md §6.2「在线歌词」）。
//
// 一个键一个 JSON 文件，放在 `<数据目录>/lyrics/`。存的是**原文**（接口给回的
// LRC 文本），不是解析好的行表：解析器以后改了（多认一种写法、换一套译文
// 分组规则），缓存下来的旧结果自动跟着变好，不用清缓存。
//
// 「没找到」也记一笔（负缓存），几天内不再为同一首歌白跑一趟；各家接口都
// 没答上来（断网）的那种失败**不记**，下次照常再问——这由 OnlineLyricsService
// 区分，这里只管存取。
//
// 不放歌曲旁边而放数据目录：手机上音乐目录多半没有写权限（SAF / MediaStore），
// 而且往用户的音乐文件夹里塞文件是另一件事（歌词视图里有「保存到歌曲旁边」）。
library;

import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';

import '../../core/atomic_file.dart' show renameOver;
import '../../platform/yx_platform.dart';
import 'online_lyrics.dart';

/// 缓存里记的时长和现在这首差超过这个数，就当不是同一首（同名同人的两首歌，
/// 比如单曲版和专辑版）。键里不带时长，所以靠这里核对。
const kLyricsCacheDurationSlackMs = 5000;

class LyricsCacheEntry {
  const LyricsCacheEntry({
    this.lyrics,
    required this.miss,
    required this.fetchedAt,
    required this.durationMs,
  });

  /// miss 为 true 时是 null。
  final OnlineLyrics? lyrics;
  final bool miss;

  /// 写入时刻（unix 毫秒）。
  final int fetchedAt;

  /// 当时那一首的时长；0 = 未知。
  final int durationMs;

  factory LyricsCacheEntry.fromJson(Map<String, dynamic> json) =>
      LyricsCacheEntry(
        lyrics: json['lyrics'] == null
            ? null
            : OnlineLyrics.fromJson(jsonObject(json['lyrics']) ?? const {}),
        miss: json['miss'] == true,
        fetchedAt:
            json['fetchedAt'] is num ? (json['fetchedAt'] as num).toInt() : 0,
        durationMs:
            json['durationMs'] is num ? (json['durationMs'] as num).toInt() : 0,
      );

  Map<String, dynamic> toJson() => {
        'v': 1,
        'miss': miss,
        'fetchedAt': fetchedAt,
        'durationMs': durationMs,
        if (lyrics != null) 'lyrics': lyrics!.toJson(),
      };
}

class LyricsCache {
  LyricsCache(
    this.dir, {
    this.missTtl = const Duration(days: 7),
    int Function()? nowMs,
  }) : _nowMs = nowMs ?? _realNow;

  static int _realNow() => DateTime.now().millisecondsSinceEpoch;

  /// 负缓存保留多久。
  final Duration missTtl;
  final String dir;
  final int Function() _nowMs;

  /// 读一条。没有、坏了、负缓存过期、时长对不上，统统返回 null。
  Future<LyricsCacheEntry?> read(String key, {int durationMs = 0}) async {
    final entry = await loadEntry(key);
    if (entry == null) return null;
    if (entry.miss && _nowMs() - entry.fetchedAt > missTtl.inMilliseconds) {
      await remove(key);
      return null;
    }
    if (entry.durationMs > 0 &&
        durationMs > 0 &&
        (entry.durationMs - durationMs).abs() > kLyricsCacheDurationSlackMs) {
      return null;
    }
    return entry;
  }

  Future<void> writeHit(String key,
          {required int durationMs, required OnlineLyrics lyrics}) =>
      storeEntry(
          key,
          LyricsCacheEntry(
            lyrics: lyrics,
            miss: false,
            fetchedAt: _nowMs(),
            durationMs: durationMs,
          ));

  Future<void> writeMiss(String key, {required int durationMs}) => storeEntry(
        key,
        LyricsCacheEntry(
            miss: true, fetchedAt: _nowMs(), durationMs: durationMs),
      );

  // —— 存取三件套。上面的 read / write* 管「留多久、算不算同一首」的规矩，
  // 这三个只管把条目放到哪、取回来。用例里的内存缓存盖掉它们
  // （test/features/lyrics/fakes.dart），widget 用例等不到真 IO。

  Future<void> remove(String key) async {
    try {
      final file = _pathOf(key);
      if (await file.exists()) await file.delete();
    } on FileSystemException {
      // 删不掉就留着：多一个文件不碍事。
    }
  }

  Future<LyricsCacheEntry?> loadEntry(String key) async {
    try {
      final text = await _pathOf(key).readAsString();
      final json = jsonObject(jsonDecode(text));
      if (json == null || json['v'] != 1) return null;
      return LyricsCacheEntry.fromJson(json);
    } on Object {
      // 文件不存在、不是 UTF-8、JSON 坏了、没权限读：都当没有。
      return null;
    }
  }

  Future<void> storeEntry(String key, LyricsCacheEntry entry) async {
    final file = _pathOf(key);
    await file.parent.create(recursive: true);
    // 临时文件 + rename：写到一半断电/被杀，留下的也只是个 .tmp。
    final tmp = File('${file.path}.tmp');
    await tmp.writeAsString(jsonEncode(entry.toJson()), flush: true);
    await renameOver(tmp, file);
  }

  File _pathOf(String key) {
    final name = sha256.convert(utf8.encode(key)).toString();
    return File('$dir${YxPlatform.pathSeparator}$name.json');
  }
}
