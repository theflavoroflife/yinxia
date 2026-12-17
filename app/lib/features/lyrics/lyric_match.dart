// 在线歌词的匹配：拿本地曲目的标题 / 艺术家 / 时长，在某家曲库的搜索结果里
// 挑出「就是这一首」的那条（design.md §6.2「在线歌词」）。
//
// 搜索接口给的是模糊结果，头一条未必是正版——同名不同人、现场版、伴奏、
// 翻唱都排在前面。这里给每条候选打分：标题对不上直接淘汰，艺术家对不上
// 淘汰，时长差太多淘汰；剩下的按「标题 → 艺术家 → 时长」的权重取最高分。
// 三家曲库共用这一套，纯函数，不碰网络。
library;

import '../../core/models/track.dart';

/// 拿去搜的那首歌：本地曲目身上的信息。
class LyricsQuery {
  const LyricsQuery({
    required this.title,
    this.artist = '',
    this.album = '',
    this.durationMs = 0,
  });

  factory LyricsQuery.of(Track track) => LyricsQuery(
        title: track.title,
        // 曲目艺术家空着时退到专辑艺术家（和列表里显示的一致）。
        artist: track.displayArtist,
        album: track.album,
        durationMs: track.durationMs,
      );

  final String title;
  final String artist;
  final String album;

  /// 0 = 未知。
  final int durationMs;

  /// 搜索关键词。
  String get keyword => artist.isEmpty ? title : '$title $artist';

  /// 去掉括号与末尾无括号版本后缀（如 `暗涌 MTV版` → `暗涌`）后的曲名主干，
  /// 用于带版本后缀首搜无果时的二次回退检索。
  String get cleanTitle => stripTitleVersionSuffix(title);

  /// 用主干曲名拼出的回退搜索关键词。
  String get cleanKeyword =>
      artist.isEmpty ? cleanTitle : '$cleanTitle $artist';

  /// 缓存键：只看归一化后的标题 + 艺术家，**不含时长**——同一首歌换个编码
  /// 时长会差零点几秒，带着它缓存就白存了。时长是否对得上由读缓存的那一头
  /// 另行核对（LyricsCache.read）。
  String get cacheKey => '${normalizeText(title)}|${normalizeText(artist)}';
}

/// 搜索结果里的一条（还没取歌词）。
class LyricsCandidate {
  const LyricsCandidate({
    required this.title,
    this.artists = const [],
    this.album = '',
    this.durationMs = 0,
  });

  final String title;
  final List<String> artists;
  final String album;

  /// 0 = 未知。
  final int durationMs;
}

/// 归一化到「可以比」的程度：小写、全角字母数字转半角、去掉空白和各种标点，
/// 只留字母、数字、中日韩文字。按码点逐个看（`runes` 已经把代理对并好了）；
/// 组合附加符之类的零宽字符一并丢掉，正好。
String normalizeText(String s) {
  final out = StringBuffer();
  for (final c0 in s.runes) {
    var c = c0;
    if (c >= 0xFF01 && c <= 0xFF5E) c -= 0xFEE0; // 全角 ASCII → 半角
    if (c >= 0x41 && c <= 0x5A) c += 0x20; // A-Z → a-z
    final isLetterOrDigit = (c >= 0x30 && c <= 0x39) ||
        (c >= 0x61 && c <= 0x7A) ||
        (c >= 0xC0 && c <= 0x24F) ||
        (c >= 0x3040 && c <= 0x30FF) ||
        (c >= 0x3400 && c <= 0x9FFF) ||
        (c >= 0xAC00 && c <= 0xD7AF) ||
        (c >= 0xF900 && c <= 0xFAFF) ||
        c > 0xFFFF; // 代理对：汉字扩展区等，原样保留
    if (isLetterOrDigit) out.writeCharCode(c);
  }
  return out.toString();
}

/// 去掉括号里的部分（`(Live)`、`（Remastered 2011）`、`[Demo]`）。
String _stripBrackets(String s) {
  var out = s;
  var changed = true;
  while (changed) {
    changed = false;
    out = out.replaceAllMapped(RegExp(r'[(\[（【][^)\]）】]*[)\]）】]'), (m) {
      changed = true;
      return ' ';
    });
  }
  return out;
}

/// 末尾以空白或分隔符（`-` / `_` / `/`）隔开的无括号版本后缀（例如 `暗涌 MTV版`、
/// `晴天 现场版`、`Song Live`、`Song 2011 Remaster`）。
final _trailingVersionSuffix = RegExp(
  r'(?:[\s\-–—_/]+(?:'
  r'(?:(?:19|20)\d{2}\s+)?(?:remastered|remaster|live|remix|acoustic|unplugged|instrumental|karaoke|mtv|mv|ktv|ost|ver\.?|version|radio\s+edit|single\s+version|album\s+version|extended\s+(?:version|mix)|original\s+mix)(?:\s+(?:19|20)\d{2})?'
  r'|(?:mtv|mv|ktv|live|dj|remix|现场|纯享|完整|加长|正式|原声|原|高清|无损|试听|单曲|专辑|录音室|重制|重置|经典|珍藏|纪念|修复|精简|剧场|影视|电影|电视|伴奏|粤语|国语|普通话|英文|日文|韩文|闽南语|方言|独唱|合唱|女声|男声|木吉他|吉他|钢琴|不插电)版'
  r'|现场|伴奏|原声带|高音质|无损'
  r'))+\s*$',
  caseSensitive: false,
);

/// 去掉标题里的括号附注以及末尾无括号版本后缀（如 `暗涌 MTV版` → `暗涌`）。
/// 如果剥离后主干变空（例如歌名本身就叫 `Live`），保留原标题不动。
String stripTitleVersionSuffix(String title) {
  final trimmed = title.trim();
  if (trimmed.isEmpty) return '';
  final noBrackets = _stripBrackets(trimmed).trim();
  final stripped = noBrackets.replaceFirst(_trailingVersionSuffix, '').trim();
  if (normalizeText(stripped).isNotEmpty) return stripped;
  if (normalizeText(noBrackets).isNotEmpty) return noBrackets;
  return trimmed;
}

/// 指示曲目可能是 MV / 现场录像轨的标记：片头片尾常见 15–35 秒画面留白，
/// 时长容差适当放宽，避免把经典歌的 MTV 版误淘汰。
const _looseDurationMarks = [
  'mtv',
  'mv',
  'ktv',
  'live',
  '现场',
  '剧场',
  '电影',
];

/// 「版本词」：候选标题里有、而本地标题里没有的那些版本（现场、伴奏、翻唱…）
/// 要扣分——本地是一首录音室版本，不该被同名的现场版顶掉。
const _versionMarks = [
  'live',
  '现场',
  'remix',
  '伴奏',
  'instrumental',
  'karaoke',
  'cover',
  '翻自',
  'acoustic',
  '钢琴',
  '吉他',
  'dj',
  '版',
];

/// 这些一出现就基本不是原唱（伴奏、纯音乐、卡拉 OK）：本地标题里没有的话
/// 直接淘汰。
const _dealBreakers = {'伴奏', 'instrumental', 'karaoke'};

/// [rawTitle]（已转小写的原始标题）里有没有这个版本词。拉丁字母的词要整词
/// 匹配——`Oliver`、`Discover` 里藏着 `live`、`cover`，但不是版本。
bool _hasMark(String rawTitle, String mark) {
  if (mark.codeUnits.every((c) => c < 0x80)) {
    return RegExp('(?<![a-z0-9])${RegExp.escape(mark)}(?![a-z0-9])')
        .hasMatch(rawTitle);
  }
  return rawTitle.contains(mark);
}

/// 本地标题：去掉括号与末尾无括号版本后缀后的「主干」。
String _titleCore(String title) =>
    normalizeText(stripTitleVersionSuffix(title));

/// 艺术家串拆成几个人（`A / B`、`A、B`、`A; B`、`A & B`、`A feat. B`）。
List<String> _splitArtists(String artist) => artist
    .split(RegExp(r'\s*[/、,;；&]\s*|\s+(?:feat\.?|ft\.?|featuring)\s+',
        caseSensitive: false))
    .map(normalizeText)
    .where((e) => e.isNotEmpty)
    .toList();

/// 本地曲目和一条候选有多像。null = 不像，淘汰；否则 0 起步、越大越像。
double? matchScore(LyricsQuery query, LyricsCandidate candidate) {
  final qt = normalizeText(query.title);
  final ct = normalizeText(candidate.title);
  if (qt.isEmpty || ct.isEmpty) return null;

  final double title;
  if (qt == ct) {
    title = 1;
  } else {
    final qCore = _titleCore(query.title);
    // 主干对得上（`Song (Live)` 对 `Song`）：算同一首，但比整串相等低一档。
    if (qCore.isNotEmpty && qCore == _titleCore(candidate.title)) {
      title = 0.8;
    } else {
      return null;
    }
  }

  final queryArtists = _splitArtists(query.artist);
  final candidateArtists = [
    for (final a in candidate.artists) ..._splitArtists(a),
  ];
  final double artist;
  if (queryArtists.isEmpty) {
    artist = 0.5; // 本地没标艺术家：不加分也不淘汰，靠标题和时长把关
  } else if (candidateArtists.isEmpty) {
    return null;
  } else {
    var best = 0.0;
    for (final qa in queryArtists) {
      for (final ca in candidateArtists) {
        if (qa == ca) {
          best = 1;
        } else if (qa.length >= 2 &&
            ca.length >= 2 &&
            (qa.contains(ca) || ca.contains(qa)) &&
            best < 0.5) {
          best = 0.5;
        }
      }
    }
    if (best == 0) return null;
    artist = best;
  }

  final qRaw = query.title.toLowerCase();
  final maxDurationDiff =
      _looseDurationMarks.any((m) => _hasMark(qRaw, m)) ? 35000 : 15000;
  final double duration;
  if (query.durationMs <= 0 || candidate.durationMs <= 0) {
    duration = 0;
  } else {
    final diff = (query.durationMs - candidate.durationMs).abs();
    if (diff <= 2000) {
      duration = 1;
    } else if (diff <= 5000) {
      duration = 0.5;
    } else if (diff <= maxDurationDiff) {
      duration = 0;
    } else {
      return null;
    }
  }

  // 本地既没标艺术家、又核对不了时长：光凭标题不敢认。
  if (queryArtists.isEmpty &&
      (query.durationMs <= 0 || candidate.durationMs <= 0)) {
    return null;
  }

  // 候选标题里的版本词本地标题没有：扣分；踩到淘汰词的直接出局。
  final cRaw = candidate.title.toLowerCase();
  var penalty = 0.0;
  for (final mark in _versionMarks) {
    if (!_hasMark(cRaw, mark) || _hasMark(qRaw, mark)) continue;
    if (_dealBreakers.contains(mark)) return null;
    penalty += 0.8;
  }
  if (penalty > 2.4) penalty = 2.4;

  final qAlbum = normalizeText(query.album);
  final albumBonus =
      qAlbum.isNotEmpty && qAlbum == normalizeText(candidate.album) ? 0.2 : 0.0;

  return title * 4 + artist * 2 + duration * 2 - penalty + albumBonus;
}

/// 从一堆搜索结果里挑最像本地曲目的那条。[describe] 把结果项变成候选。
/// 都不像返回 null；平分取先出现的（搜索接口自己的相关度排序就是平手裁判）。
T? bestCandidate<T>(
  Iterable<T> items,
  LyricsQuery query,
  LyricsCandidate Function(T item) describe,
) {
  T? best;
  var bestScore = double.negativeInfinity;
  for (final item in items) {
    final score = matchScore(query, describe(item));
    if (score == null || score <= bestScore) continue;
    best = item;
    bestScore = score;
  }
  return best;
}
