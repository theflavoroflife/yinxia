// 在线歌词的 provider 抽象（design.md §6.2「在线歌词」）。
//
// 一家歌词接口 = 一个 [OnlineLyricsProvider]：给它本地曲目的信息，它回一份
// 原文（LRC 文本）和可选的译文 / 音译，或者「没找到」（null）。网络层面的
// 问题（连不上、超时）照 SourceHttpException 往外抛，由 OnlineLyricsService
// 决定换下一家——「没有」和「没问成」是两回事，后者不该写进负缓存。
//
// 一次问答是三步：[OnlineLyricsProvider.candidates] 搜出候选 → 自动匹配在
// 里头挑最像的一条（[bestCandidate]）→ [OnlineLyricsProvider.fetch] 取词。
// 自动匹配挑错了，用户可以从候选里手选一条（[rankCandidates]），不用再搜。
//
// 这里只搬文本，不解析：解析在核心（`lyrics.parse`），本地 .lrc 和在线歌词
// 走同一套语法。HTTP 走曲源那一层的 SourceHttpClient（限速 / 重试都在外面
// 的 ThrottledSourceHttpClient 里），用例里整个换成假的。
library;

import 'lyric_match.dart';

/// 一家接口给回的歌词原文。
class OnlineLyrics {
  const OnlineLyrics({
    required this.provider,
    required this.providerName,
    required this.text,
    this.translation = '',
    this.transliteration = '',
    this.manual = false,
    this.candidateKey = '',
  });

  /// `qq` / `lrclib`，也是 config.json `lyrics.<id>.enabled` 的键。
  final String provider;

  /// 展示名（「歌词来自 QQ 音乐」）。
  final String providerName;

  /// 原文，LRC 文本（少数接口只给纯文本）。
  final String text;

  /// 译文 / 音译，各自是独立的一整段 LRC；没有就留空。
  final String translation;
  final String transliteration;

  /// 用户在「换一条」里手选的，不是自动匹配挑的。出处栏据此标「手动选择」；
  /// 「重新搜索」（OnlineLyricsService.forget）会把它忘掉、回到自动匹配。
  final bool manual;

  /// 这份歌词是哪家搜索结果里的哪一条（[OnlineLyricsCandidate.key]）。
  /// 自动匹配的和手选的都记，只用来在「换一条」的列表里认出「现在显示的
  /// 就是这一条」；老缓存里没有这个键，读出来是空串。
  final String candidateKey;

  /// 缓存里认一条候选的写法：`<provider>:<candidateKey>`。
  static String refKeyOf(String provider, String candidateKey) =>
      '$provider:$candidateKey';

  Map<String, dynamic> toJson() => {
        'provider': provider,
        'providerName': providerName,
        'text': text,
        'translation': translation,
        'transliteration': transliteration,
        if (manual) 'manual': true,
        if (candidateKey.isNotEmpty) 'candidateKey': candidateKey,
      };

  factory OnlineLyrics.fromJson(Map<String, dynamic> json) => OnlineLyrics(
        provider: jsonString(json['provider']),
        providerName: jsonString(json['providerName']),
        text: jsonString(json['text']),
        translation: jsonString(json['translation']),
        transliteration: jsonString(json['transliteration']),
        manual: json['manual'] == true,
        candidateKey: jsonString(json['candidateKey']),
      );

  /// 这一份标成「用户手选的 [candidateKey] 那一条」。
  OnlineLyrics asManual(String candidateKey) => OnlineLyrics(
        provider: provider,
        providerName: providerName,
        text: text,
        translation: translation,
        transliteration: transliteration,
        manual: true,
        candidateKey: candidateKey,
      );
}

/// 某一家搜到的一条候选（「换一条」的列表用）。[LyricsCandidate] 只够拿去
/// 打分，这个还知道「是哪一家的哪一条、歌词怎么取」。
class OnlineLyricsCandidate {
  const OnlineLyricsCandidate({
    required this.title,
    required this.key,
    required this.provider,
    required this.providerName,
    this.artists = const [],
    this.album = '',
    this.durationMs = 0,
    this.synced,
    this.lyrics,
  });

  final String title;
  final List<String> artists;
  final String album;

  /// 0 = 未知。
  final int durationMs;

  /// 这家认它的凭据：QQ 的 songmid、LRCLIB 的条目 id。
  final String key;

  /// 和 [OnlineLyrics.provider] / [OnlineLyrics.providerName] 同义。
  final String provider;
  final String providerName;

  /// 带不带时间轴；搜的时候看不出来（QQ 要取了词才知道）是 null。
  final bool? synced;

  /// 搜索结果里就带着歌词的（LRCLIB）：取词不用再请求。
  final OnlineLyrics? lyrics;

  /// 拿去打分的那一份。
  LyricsCandidate get match => LyricsCandidate(
        title: title,
        artists: artists,
        album: album,
        durationMs: durationMs,
      );

  String get refKey => OnlineLyrics.refKeyOf(provider, key);
}

/// 「换一条」列表里的一行：一条候选 + 它和本地曲目有多像。
class LyricsCandidateHit {
  const LyricsCandidateHit({required this.candidate, required this.score});

  final OnlineLyricsCandidate candidate;

  /// [matchScore] 的分；null = 自动匹配不认它（标题 / 艺术家对不上），手选
  /// 照收，排在列表最后。
  final double? score;
}

/// 「换一条」列表的顺序：像的排前面，自动匹配不认的排最后；平分保持来的
/// 先后（启用的顺序、搜索结果自己的相关度）。
List<LyricsCandidateHit> rankCandidates(
  Iterable<OnlineLyricsCandidate> candidates,
  LyricsQuery query,
) {
  var order = 0;
  final rows = [
    for (final candidate in candidates)
      (
        hit: LyricsCandidateHit(
            candidate: candidate, score: matchScore(query, candidate.match)),
        order: order++,
      ),
  ];
  // List.sort 不保证稳定，平分的按记下的先后排。
  rows.sort((a, b) {
    final aScore = a.hit.score;
    final bScore = b.hit.score;
    if (aScore == null || bScore == null) {
      // 都不认保持先后；不认的排后面。
      return aScore == bScore
          ? a.order.compareTo(b.order)
          : (aScore == null ? 1 : -1);
    }
    final byScore = bScore.compareTo(aScore);
    return byScore != 0 ? byScore : a.order.compareTo(b.order);
  });
  return [for (final row in rows) row.hit];
}

abstract interface class OnlineLyricsProvider {
  String get id;

  String get name;

  /// 自动匹配：搜 → 挑最像的一条 → 取词。没找到返回 null；网络问题抛
  /// SourceHttpException。
  Future<OnlineLyrics?> lookup(LyricsQuery query);

  /// 这家搜到的候选，搜索结果自己的顺序。「换一条」的列表用，[lookup] 也从
  /// 里头挑。没搜到是空列表；网络问题抛 SourceHttpException。
  Future<List<OnlineLyricsCandidate>> candidates(LyricsQuery query);

  /// 取一条候选的歌词（必须是这家 [candidates] 给过的）。没取到返回 null。
  Future<OnlineLyrics?> fetch(OnlineLyricsCandidate candidate);
}

// —— 几家接口的 JSON 形状各不相同，取值的兜底写法集中在这儿 ——

Map<String, dynamic>? jsonObject(Object? v) =>
    v is Map<String, dynamic> ? v : null;

List<dynamic>? jsonArray(Object? v) => v is List ? v : null;

Map<String, dynamic>? jsonField(Map<String, dynamic>? obj, String key) =>
    jsonObject(obj?[key]);

List<dynamic>? jsonListField(Map<String, dynamic>? obj, String key) =>
    jsonArray(obj?[key]);

String jsonString(Object? v) => v is String ? v : '';

/// 秒 → 毫秒。不是数字或不是正数当未知（0）。
int secondsToMs(Object? v) => v is num && v > 0 ? (v * 1000).round() : 0;
