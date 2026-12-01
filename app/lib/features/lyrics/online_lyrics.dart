// 在线歌词的 provider 抽象（design.md §6.2「在线歌词」）。
//
// 一家歌词接口 = 一个 [OnlineLyricsProvider]：给它本地曲目的信息，它回一份
// 原文（LRC 文本）和可选的译文 / 音译，或者「没找到」（null）。网络层面的
// 问题（连不上、超时）照 SourceHttpException 往外抛，由 OnlineLyricsService
// 决定换下一家——「没有」和「没问成」是两回事，后者不该写进负缓存。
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

  Map<String, dynamic> toJson() => {
        'provider': provider,
        'providerName': providerName,
        'text': text,
        'translation': translation,
        'transliteration': transliteration,
      };

  factory OnlineLyrics.fromJson(Map<String, dynamic> json) => OnlineLyrics(
        provider: jsonString(json['provider']),
        providerName: jsonString(json['providerName']),
        text: jsonString(json['text']),
        translation: jsonString(json['translation']),
        transliteration: jsonString(json['transliteration']),
      );
}

abstract interface class OnlineLyricsProvider {
  String get id;

  String get name;

  /// 找这首歌的歌词。没找到返回 null；网络问题抛 SourceHttpException。
  Future<OnlineLyrics?> lookup(LyricsQuery query);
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
