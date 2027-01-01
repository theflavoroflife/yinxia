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

  factory LyricsQuery.of(Track track) {
    final (:title, :artist) =
        splitArtistTitle(track.title, track.displayArtist);
    return LyricsQuery(
      title: title,
      // 曲目艺术家空着时退到专辑艺术家；若仍为空且标题形如「歌手 - 歌名」，
      // 自动拆分后再交给三家歌词源检索和打分。
      artist: artist,
      album: track.album,
      durationMs: track.durationMs,
    );
  }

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

/// 当音频缺标签、标题直接用了文件名（如 `许茹芸 - 深渊`、`01. 张学友 - 春风秋雨`）
/// 时，把「歌手 - 歌名」拆开供在线歌词搜索和打分使用。
/// - 必须带空白包围的分隔符（` - ` / ` – ` / ` — `），不误拆 `X-Ray` 这类连字符词；
/// - 已有艺术家且标题以「该艺术家 - 」开头时，顺手去掉重复前缀。
({String title, String artist}) splitArtistTitle(
  String rawTitle,
  String rawArtist,
) {
  final trimmedTitle = rawTitle.trim();
  final trimmedArtist = rawArtist.trim();
  if (trimmedTitle.isEmpty) return (title: '', artist: trimmedArtist);

  // 去掉可选的开头曲目编号（如 `01. `、`01 - `、`02_`）。
  final withoutTrackNo = trimmedTitle.replaceFirst(
    RegExp(r'^\d{1,3}\s*(?:[.\-_、]\s*)+'),
    '',
  );
  final sep = RegExp(r'\s+[-–—]\s+');
  final match = sep.firstMatch(withoutTrackNo);
  if (match == null) {
    return (title: trimmedTitle, artist: trimmedArtist);
  }
  final left = withoutTrackNo.substring(0, match.start).trim();
  final right = withoutTrackNo.substring(match.end).trim();
  if (left.isEmpty || right.isEmpty) {
    return (title: trimmedTitle, artist: trimmedArtist);
  }
  if (trimmedArtist.isEmpty) {
    return (title: right, artist: left);
  }
  if (normalizeText(left) == normalizeText(trimmedArtist)) {
    return (title: right, artist: trimmedArtist);
  }
  return (title: trimmedTitle, artist: trimmedArtist);
}

/// 首轮在线歌词检索未命中时的回退候选查询（按顺序去重，保留时长供打分校验）：
/// 1. 去掉 `（）` / `()` / `[]` / `【】` 等括号内容及版本后缀后的主干歌名；
/// 2. 按常见分隔符（`-` / `–` / `—` / `_` / `|` / `·` / `/`）切分前后段，
///    先试「前段=歌手、后段=歌名」，再试「前段=歌名、后段=歌手」。
List<LyricsQuery> fallbackLyricsQueries(LyricsQuery query) {
  final out = <LyricsQuery>[];
  final seen = <String>{query.cacheKey};

  void add(String title, String artist) {
    final t = title.trim();
    final a = artist.trim();
    if (t.isEmpty) return;
    final candidate = LyricsQuery(
      title: t,
      artist: a,
      album: query.album,
      durationMs: query.durationMs,
    );
    if (seen.add(candidate.cacheKey)) out.add(candidate);
  }

  final rawTitle = query.title.trim();
  // 1) 去掉括号内容 / 版本后缀（如「深渊（现场版）」→「深渊」）。
  final stripped = stripTitleVersionSuffix(rawTitle);
  if (stripped.isNotEmpty && stripped != rawTitle) {
    add(stripped, query.artist);
  }

  // 2) 按特殊字符切分前后两段（先去掉开头曲目编号和括号内容）。
  final base = (stripped.isNotEmpty ? stripped : rawTitle).replaceFirst(
    RegExp(r'^\d{1,3}\s*(?:[.\-_、]\s*)+'),
    '',
  );
  final sep = RegExp(r'\s*(?:[-–—_|·/])\s*');
  final parts =
      base.split(sep).map((s) => s.trim()).where((s) => s.isNotEmpty).toList();
  if (parts.length == 2) {
    final left = parts[0];
    final right = parts[1];
    // 先试「前段=歌手，后段=歌名」
    add(right, left);
    // 再试「前段=歌名，后段=歌手」
    add(left, right);
  } else if (parts.length > 2) {
    // 多段时尝试第一段与最后一段互为歌手/歌名。
    add(parts.last, parts.first);
    add(parts.first, parts.last);
  }

  return out;
}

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

/// 常见华语/港台/日系歌手在国际歌词库（LRCLIB 等）里的中英/简繁/外文别名组。
/// 每组内的任意写法互为等价别名；同时保留一份原始检索名供二次搜索使用。
const List<List<String>> _artistAliasGroups = [
  ['王菲', 'Faye Wong', 'Wong, Faye'],
  ['周杰伦', '周杰倫', 'Jay Chou'],
  ['陈奕迅', '陳奕迅', 'Eason Chan'],
  ['林俊杰', '林俊傑', 'JJ Lin'],
  ['张学友', '張學友', 'Jacky Cheung'],
  ['刘德华', '劉德華', 'Andy Lau'],
  ['张国荣', '張國榮', 'Leslie Cheung'],
  ['梁静茹', '梁靜茹', 'Fish Leong'],
  ['孙燕姿', '孫燕姿', 'Stefanie Sun'],
  ['蔡依林', 'Jolin Tsai'],
  ['五月天', 'Mayday'],
  ['邓紫棋', '鄧紫棋', 'G.E.M.', 'GEM'],
  ['陶喆', 'David Tao'],
  ['王力宏', 'Leehom Wang', 'Wang Leehom'],
  ['莫文蔚', 'Karen Mok'],
  ['张惠妹', '張惠妹', 'A-Mei', 'aMEI'],
  ['林忆莲', '林憶蓮', 'Sandy Lam'],
  ['谢霆锋', '謝霆鋒', 'Nicholas Tse'],
  ['陈慧娴', '陳慧嫻', 'Priscilla Chan'],
  ['梅艳芳', '梅艷芳', 'Anita Mui'],
  ['谭咏麟', '譚詠麟', 'Alan Tam'],
  ['李克勤', 'Hacken Lee'],
  ['许嵩', '許嵩', 'Xu Song', 'Vae'],
  ['薛之谦', '薛之謙', 'Joker Xue'],
  ['毛不易', 'Mao Buyi'],
  ['李荣浩', '李榮浩', 'Ronghao Li', 'Li Ronghao'],
  ['田馥甄', 'Hebe Tien'],
  ['杨千嬅', '楊千嬅', 'Miriam Yeung'],
  ['容祖儿', '容祖兒', 'Joey Yung'],
  ['张敬轩', '張敬軒', 'Hins Cheung'],
  ['古巨基', 'Leo Ku'],
  ['林宥嘉', 'Yoga Lin'],
  ['萧敬腾', '蕭敬騰', 'Jam Hsiao'],
  ['周深', 'Zhou Shen', 'Charlie Zhou'],
  ['生物股长', '生物股長', 'いきものがかり', 'Ikimonogakari'],
  ['中岛美雪', '中島みゆき', 'Miyuki Nakajima'],
  ['飞儿乐团', '飛兒樂團', 'F.I.R.', 'FIR'],
  ['S.H.E', 'SHE'],
  ['告五人', 'Accusefive'],
  ['草东没有派对', '草東沒有派對', 'No Party For Cao Dong'],
  ['蔡健雅', 'Tanya Chua'],
  ['戴佩妮', 'Penny Tai'],
  ['梁咏琪', '梁詠琪', 'Gigi Leung'],
  ['郑秀文', '鄭秀文', 'Sammi Cheng'],
  ['卢广仲', '盧廣仲', 'Crowd Lu'],
  ['韦礼安', '韋禮安', 'WeiBird'],
  ['苏打绿', '蘇打綠', 'Sodagreen'],
  ['吴青峰', '吳青峰', 'Wu Qingfeng', 'Qing Feng Wu'],
  ['李宗盛', 'Jonathan Lee'],
  ['罗大佑', '羅大佑', 'Lo Ta-Yu'],
  ['朴树', '樸樹', 'Pu Shu'],
  ['许巍', '許巍', 'Xu Wei'],
  ['伍佰', 'Wu Bai'],
  ['任贤齐', '任賢齊', 'Richie Jen'],
  ['张信哲', '張信哲', 'Jeff Chang'],
  ['齐秦', '齊秦', 'Chyi Chin'],
  ['林志炫', 'Terry Lin'],
  ['温岚', '溫嵐', 'Landy Wen'],
  ['李玟', 'CoCo Lee', 'CoCo李玟'],
  ['萧亚轩', '蕭亞軒', 'Elva Hsiao'],
  ['张韶涵', '張韶涵', 'Angela Zhang'],
  ['杨丞琳', '楊丞琳', 'Rainie Yang'],
  ['王心凌', 'Cyndi Wang'],
  ['潘玮柏', '潘瑋柏', 'Will Pan'],
  ['胡彦斌', '胡彥斌', 'Tiger Hu'],
  ['张杰', '張杰', 'Jason Zhang'],
  ['张靓颖', '張靚穎', 'Jane Zhang'],
  ['徐佳莹', '徐佳瑩', 'Lala Hsu'],
  ['郁可唯', 'Yisa Yu'],
  ['陈绮贞', '陳綺貞', 'Cheer Chen'],
  ['刘若英', '劉若英', 'Rene Liu'],
  ['范玮琪', '范瑋琪', 'Christine Fan'],
  ['张宇', '張宇', 'Phil Chang'],
  ['动力火车', '動力火車', 'Power Station'],
  ['信乐团', '信樂團', 'Shin'],
];

final Map<String, int> _artistGroupIndex = () {
  final map = <String, int>{};
  for (var i = 0; i < _artistAliasGroups.length; i++) {
    for (final alias in _artistAliasGroups[i]) {
      final norm = normalizeText(alias);
      if (norm.isNotEmpty) map[norm] = i;
    }
  }
  return map;
}();

/// 返回歌手可用于国际歌词库（如 LRCLIB）二次检索的常见别名（不含原字符串本身）。
List<String> artistSearchAliases(String artist) {
  final rawNorm = normalizeText(artist);
  final seen = <String>{if (rawNorm.isNotEmpty) rawNorm};
  final out = <String>[];
  for (final token in _splitArtists(artist)) {
    final groupIdx = _artistGroupIndex[token];
    if (groupIdx == null) continue;
    for (final alias in _artistAliasGroups[groupIdx]) {
      final norm = normalizeText(alias);
      if (norm.isNotEmpty && seen.add(norm)) {
        out.add(alias);
      }
    }
  }
  return out;
}

/// 歌手是否可能存在中英/简繁/日韩跨语种错配（例如「王菲」在 LRCLIB 里存成「Faye Wong」）：
/// 仅当歌手含非 ASCII 字符或命中别名表时才在无结果时做仅歌名/别名回退，避免给纯英文歌手
/// 多发无谓的搜索请求。
bool needsCrossLanguageArtistFallback(String artist) {
  if (artist.trim().isEmpty) return false;
  if (artist.runes.any((r) => r > 0x7F)) return true;
  return artistSearchAliases(artist).isNotEmpty;
}

bool _isSameArtistAlias(String a, String b) {
  final ga = _artistGroupIndex[a];
  if (ga == null) return false;
  return _artistGroupIndex[b] == ga;
}

/// 艺术家串拆成几个人（`A / B`、`A、B`、`A; B`、`A & B`、`A feat. B`），
/// 同时把括号里附带的英文/中文别名（如 `王菲 (Faye Wong)`）拆出来一起参与匹配，
/// 并支持「姓, 名」（如 `Wong, Faye` → `Faye Wong`）倒装归一。
List<String> _splitArtists(String artist) {
  final rawParts = artist.split(RegExp(
    r'\s*[/、;；&]\s*|\s+(?:feat\.?|ft\.?|featuring)\s+',
    caseSensitive: false,
  ));
  final out = <String>{};
  for (final part in rawParts) {
    // 兼容逗号分隔的多个歌手或「姓, 名」倒装（如 `Wong, Faye`）。
    final commaMatch =
        RegExp(r'^\s*([A-Za-z]+)\s*,\s*([A-Za-z]+)\s*$').firstMatch(part);
    if (commaMatch != null) {
      final swapped =
          normalizeText('${commaMatch.group(2)} ${commaMatch.group(1)}');
      if (swapped.isNotEmpty) out.add(swapped);
    }
    for (final piece in part.split(RegExp(r'\s*[,，]\s*'))) {
      final whole = normalizeText(piece);
      if (whole.isNotEmpty) out.add(whole);
      final noBrackets = normalizeText(_stripBrackets(piece));
      if (noBrackets.isNotEmpty) out.add(noBrackets);
      for (final m in RegExp(r'[(\[（【]([^)\]）】]+)[)\]）】]').allMatches(piece)) {
        final inside = normalizeText(m.group(1) ?? '');
        if (inside.isNotEmpty) out.add(inside);
      }
    }
  }
  return out.toList();
}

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
        } else if (_isSameArtistAlias(qa, ca) && best < 0.95) {
          best = 0.95;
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
