// `lyrics.get` / `lyrics.parse` 的返回（design.md §4.2 / §6.2「歌词」）。解析在
// 核心做完了（meta/lyrics.h：编码、时间戳、offset、逐字标记、译文 / 音译分组
// 都处理过），这里只是收形状，外加两个纯函数：算「此刻该高亮哪几行」、把一份
// 歌词写回 LRC 文本（在线歌词「保存到歌曲旁边」用）。
import 'json.dart';

/// 同一时刻的几行里，第一行是原文，其余是它的译文或音译（罗马音 / 拼音）。
/// 核心按时间戳分组并按文字种类判定（meta/lyrics.h）。
enum LyricKind {
  original,
  translation,
  transliteration;

  static LyricKind parse(Object? value) {
    for (final k in values) {
      if (k.name == value) return k;
    }
    return LyricKind.original;
  }
}

/// 增强型 LRC 的一个词：`<mm:ss.xx>` 开启的那一段文字，连同它后面到下一个
/// 词之前的空白。
class LyricWord {
  const LyricWord({required this.timeMs, required this.text});

  /// 这个词开始的时刻（毫秒）。
  final int timeMs;
  final String text;

  factory LyricWord.fromJson(Map<String, dynamic> json) => LyricWord(
        timeMs: asInt(json['timeMs']),
        text: asString(json['text']),
      );

  Map<String, dynamic> toJson() => {'timeMs': timeMs, 'text': text};
}

class LyricLine {
  const LyricLine({
    required this.timeMs,
    required this.text,
    this.kind = LyricKind.original,
    this.words = const [],
  });

  /// 这一行开始的时刻（毫秒）。不同步的歌词为 null。
  ///
  /// 译文 / 音译行已经对齐到它那组原文行的时刻，所以 [activeLyricRange] 只比
  /// 相等就能把一整组一起点亮。
  final int? timeMs;

  /// 可以是空串：同步歌词里的空行是间奏，播到那儿高亮从上一句移开。
  final String text;

  final LyricKind kind;

  bool get isOriginal => kind == LyricKind.original;

  /// 逐字时间。只有带 `<mm:ss.xx>` 标记的原文行才有；拼接起来就是 [text]。
  final List<LyricWord> words;

  bool get hasWords => words.isNotEmpty;

  factory LyricLine.fromJson(Map<String, dynamic> json) => LyricLine(
        timeMs: asIntOrNull(json['timeMs']),
        text: asString(json['text']),
        kind: LyricKind.parse(json['kind']),
        words: asList(json['words'], LyricWord.fromJson),
      );

  /// 和 [fromJson] 读的是同一组键（电脑上的网页服务原样交给浏览器，
  /// design.md §23.2 的 `/api/lyrics/{id}`）。
  Map<String, dynamic> toJson() => {
        'timeMs': timeMs,
        'text': text,
        'kind': kind.name,
        if (words.isNotEmpty) 'words': [for (final w in words) w.toJson()],
      };
}

class Lyrics {
  const Lyrics({
    required this.source,
    required this.synced,
    required this.lines,
    this.provider,
    this.providerName,
    this.manual = false,
    this.candidateKey = '',
  });

  static const none = Lyrics(source: null, synced: false, lines: []);

  /// `edit`（在 App 里改过的，§6.2「改歌词」）/ `sidecar`（同名 .lrc）/
  /// `embedded`（内嵌标签）/ `online`（在线歌词）/ null（没有歌词）。
  final String? source;

  /// 为 true 时 [lines] 按 timeMs 升序，可以滚动高亮；false 只能静态展示。
  final bool synced;

  final List<LyricLine> lines;

  /// 在线歌词来自哪家（`qq` / `lrclib`）和它的展示名。本地歌词为 null。
  final String? provider;
  final String? providerName;

  /// 在线歌词是用户在「换一条」里手选的，不是自动匹配挑的。
  final bool manual;

  /// 这份在线歌词对应哪一条搜索结果（那一家自己的 key：QQ 的 songmid、
  /// LRCLIB 的条目 id）；不知道（本地歌词、老缓存）是空串。
  final String candidateKey;

  /// 和 `OnlineLyricsCandidate.refKey` 同一个写法（`<provider>:<key>`）：
  /// 「换一条」的列表靠它在里头认出「现在显示的就是这一条」。
  String get refKey => '$provider:$candidateKey';

  bool get isEmpty => lines.isEmpty;

  bool get isOnline => source == 'online';

  factory Lyrics.fromJson(Map<String, dynamic> json) => Lyrics(
        source: asStringOrNull(json['source']),
        synced: asBool(json['synced']),
        lines: asList(json['lines'], LyricLine.fromJson),
        provider: asStringOrNull(json['provider']),
        providerName: asStringOrNull(json['providerName']),
      );

  /// 交给网页服务的形状（design.md §23.2 的 `/api/lyrics/{id}`）：和 [fromJson]
  /// 读的是同一组键；`manual` / `candidateKey` 只在电脑上「换一条」时有用，不带。
  Map<String, dynamic> toJson() => {
        'source': source,
        'synced': synced,
        'lines': [for (final line in lines) line.toJson()],
        'provider': provider,
        'providerName': providerName,
      };

  Lyrics withProvider({
    required String id,
    required String name,
    bool manual = false,
    String candidateKey = '',
  }) =>
      Lyrics(
        source: source,
        synced: synced,
        lines: lines,
        provider: id,
        providerName: name,
        manual: manual,
        candidateKey: candidateKey,
      );
}

/// [positionMs] 时该高亮的行，半开区间 `[start, end)`。
///
/// 同一时刻的几行（原文 + 译文，核心保证它们挨着、时间戳相等）一起高亮。
/// 还没到第一句（前奏）或者歌词不同步时返回 null。
({int start, int end})? activeLyricRange(
    List<LyricLine> lines, int positionMs) {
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

/// 把一份同步歌词写回 LRC 文本（UTF-8，换行 `\n`，不带 BOM）。
///
/// 原文行的逐字时间原样写回 `<mm:ss.xx>词`；译文 / 音译行作为同一时刻的
/// 普通行跟在它那一组后面——这正是核心解析器认的双语写法，写出去再读回来
/// 是同一份。不同步的歌词没有时间轴可写，逐行输出纯文本。
String toLrcText(Lyrics lyrics) {
  final out = StringBuffer();
  for (final line in lyrics.lines) {
    final head = line.timeMs == null ? '' : lrcTimestamp(line.timeMs!);
    // 逐字时间写回尖括号：`[行首]<词1>词1<词2>词2`，和增强型 LRC 一个写法。
    final body = line.hasWords
        ? line.words.map((w) => '<${lrcClock(w.timeMs)}>${w.text}').join()
        : line.text;
    out
      ..write(head)
      ..write(body)
      ..write('\n');
  }
  return out.toString();
}

/// 毫秒 → `[mm:ss.xx]`（LRC 最常见的两位小数写法）。
String lrcTimestamp(int ms) => '[${lrcClock(ms)}]';

/// 毫秒 → `mm:ss.xx`。逐位截断而不是四舍五入：免得 59.997 变成 `01:00.00`
/// 把顺序弄乱。
String lrcClock(int ms) {
  final clamped = ms < 0 ? 0 : ms;
  final minutes = clamped ~/ 60000;
  final seconds = (clamped ~/ 1000) % 60;
  final centis = (clamped ~/ 10) % 100;
  return '${minutes.toString().padLeft(2, '0')}:'
      '${seconds.toString().padLeft(2, '0')}.'
      '${centis.toString().padLeft(2, '0')}';
}
