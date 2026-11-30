// `lyrics.get` 的返回（design.md §4.2 / §6.2「歌词」）。解析在核心做完了
// （meta/lyrics.h：编码、时间戳、offset、逐字标记都处理过），这里只是收形状，
// 外加一个纯函数算「此刻该高亮哪几行」，给播放页的歌词视图用。
import 'json.dart';

class LyricLine {
  const LyricLine({required this.timeMs, required this.text});

  /// 这一行开始的时刻（毫秒）。不同步的歌词为 null。
  final int? timeMs;

  /// 可以是空串：同步歌词里的空行是间奏，播到那儿高亮从上一句移开。
  final String text;

  factory LyricLine.fromJson(Map<String, dynamic> json) => LyricLine(
        timeMs: asIntOrNull(json['timeMs']),
        text: asString(json['text']),
      );
}

class Lyrics {
  const Lyrics({required this.source, required this.synced, required this.lines});

  static const none = Lyrics(source: null, synced: false, lines: []);

  /// `sidecar`（同名 .lrc）/ `embedded`（内嵌标签）/ null（没有歌词）。
  final String? source;

  /// 为 true 时 [lines] 按 timeMs 升序，可以滚动高亮；false 只能静态展示。
  final bool synced;

  final List<LyricLine> lines;

  bool get isEmpty => lines.isEmpty;

  factory Lyrics.fromJson(Map<String, dynamic> json) => Lyrics(
        source: asStringOrNull(json['source']),
        synced: asBool(json['synced']),
        lines: asList(json['lines'], LyricLine.fromJson),
      );
}

/// [positionMs] 时该高亮的行，半开区间 `[start, end)`。
///
/// 同一时刻的几行（原文 + 译文，核心稳定排序保证了它们挨着）一起高亮。
/// 还没到第一句（前奏）或者歌词不同步时返回 null。
({int start, int end})? activeLyricRange(List<LyricLine> lines, int positionMs) {
  // 最后一个 timeMs <= positionMs 的行。行表有序，二分。
  var lo = 0;
  var hi = lines.length;
  while (lo < hi) {
    final mid = (lo + hi) >> 1;
    final t = lines[mid].timeMs;
    if (t != null && t <= positionMs) {
      lo = mid + 1;
    } else {
      hi = mid;
    }
  }
  final last = lo - 1;
  if (last < 0) return null;
  final time = lines[last].timeMs;
  var start = last;
  while (start > 0 && lines[start - 1].timeMs == time) {
    start--;
  }
  return (start: start, end: last + 1);
}
