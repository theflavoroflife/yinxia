// 在线歌词的调度（design.md §6.2「在线歌词」）：缓存 → 各家接口轮着问 → 交核心解析。
//
// 调用方只管问「这首歌有没有在线歌词」。这里管三件事：
//   · 先查磁盘缓存，命中就不发请求（正缓存一直有效，「重新搜索」才绕过；
//     负缓存 7 天）；
//   · 按顺序问启用的几家：谁先给出**带时间轴**的用谁的；某家只给得出纯文本
//     的先攥着垫底，后面的源要是有带时间轴的就盖过它；
//   · 「没找到」写负缓存，「没问成」（网络错误、返回的文本解不出东西）不写。
//
// 解析不在这儿做：文本交回 `lyrics.parse`（核心），本地 .lrc 和在线歌词
// 同一个解析器。所以 parse 是注进来的一个函数，用例里可以换成不碰核心的。
library;

import '../discover/data/source_http.dart';
import '../../core/models/lyrics.dart';
import 'lyric_match.dart';
import 'lyrics_cache.dart';
import 'online_lyrics.dart';

class OnlineLyricsService {
  OnlineLyricsService({
    required LyricsCache cache,
    required List<OnlineLyricsProvider> providers,
    required Future<Lyrics> Function(OnlineLyrics raw) parse,
  })  : _cache = cache,
        _providers = providers,
        _parse = parse;

  final LyricsCache _cache;
  final List<OnlineLyricsProvider> _providers;
  final Future<Lyrics> Function(OnlineLyrics raw) _parse;

  bool get isEmpty => _providers.isEmpty;

  /// 现在启用的几家（设置页「歌词」卡的展示用）。
  List<OnlineLyricsProvider> get providers => List.unmodifiable(_providers);

  /// 找这首歌的在线歌词。[refresh] 为 true 时跳过缓存并重写。
  Future<Lyrics?> lookup(LyricsQuery query, {bool refresh = false}) async {
    final key = query.cacheKey;
    if (_providers.isEmpty) return null;
    if (!refresh) {
      final cached = await _cache.read(key, durationMs: query.durationMs);
      if (cached != null) {
        if (cached.miss) return null;
        final lyrics = cached.lyrics;
        if (lyrics != null) {
          try {
            return await _parse(lyrics);
          } on Object {
            // 缓存里的文本现在解不动了（解析器变了之类）：当没有，重新去问。
          }
        }
      }
    }

    if (_providers.isEmpty) return null;

    OnlineLyrics? fallback;
    var unreachable = false; // 有没有哪家没问成（网络错误）
    for (final provider in _providers) {
      final OnlineLyrics found;
      try {
        final result = await provider.lookup(query);
        if (result == null) continue; // 这家明确说没有
        found = result;
      } on SourceHttpException {
        unreachable = true;
        continue; // 没问成：换下一家，这次不算数
      }
      try {
        final lyrics = await _parse(found);
        if (lyrics.synced) {
          await _cache.writeHit(key,
              durationMs: query.durationMs, lyrics: found);
          return lyrics;
        }
        if (lyrics.lines.isNotEmpty) fallback ??= found;
      } on Object {
        // 这家给的文本解不出东西：当它没给。
      }
    }

    if (fallback != null) {
      await _cache.writeHit(key,
          durationMs: query.durationMs, lyrics: fallback);
      return _parse(fallback);
    }
    // 每家都问过了才记「没有」；中间有谁没问成就不记，下次接着问。
    if (!unreachable) await _cache.writeMiss(key, durationMs: query.durationMs);
    return null;
  }

  /// 忘掉这首歌的缓存（正负都算）。「重新搜索」用。空壳（没有启用的源）
  /// 没有缓存可忘。
  Future<void> forget(LyricsQuery query) =>
      _providers.isEmpty ? Future.value() : _cache.remove(query.cacheKey);
}
