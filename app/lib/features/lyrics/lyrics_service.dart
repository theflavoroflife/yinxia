// 在线歌词的调度（design.md §6.2「在线歌词」）：缓存 → 各家接口轮着问 → 交核心解析。
//
// 调用方只管问「这首歌有没有在线歌词」。这里管三件事：
//   · 先查磁盘缓存，命中就不发请求（正缓存一直有效，「重新搜索」才绕过；
//     负缓存 7 天）；
//   · 按顺序问启用的几家：谁先给出**带时间轴**的用谁的；某家只给得出纯文本
//     的先攥着垫底，后面的源要是有带时间轴的就盖过它；
//   · 「没找到」写负缓存，「没问成」（网络错误、返回的文本解不出东西）不写。
//
// 自动匹配挑错了，用户可以从候选里手选一条：[OnlineLyricsService.candidates]
// 把各家搜到的列出来，[OnlineLyricsService.choose] 取词并记进缓存（标成手选，
// [OnlineLyrics.manual]）。手选的和自动匹配的在缓存里是同一份东西、互相覆盖，
// 所以规则只有一句：选中的会一直用到点「重新搜索」为止。
//
// 解析不在这儿做：文本交回 `lyrics.parse`（核心），本地 .lrc 和在线歌词
// 同一个解析器。所以 parse 是注进来的一个函数，用例里可以换成不碰核心的。
// 解析出来的 Lyrics 要带上 raw 上的出处 / 手选标记（lyricsServiceProvider
// 里用 withProvider），播放页才知道出处栏怎么写。
library;

import 'package:yinxia/l10n/yx_l10n.dart';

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
    // 首轮按原查询搜；如果没找到带时间轴歌词，再按「去括号 / 分隔符切分前后段」回退试搜。
    final attempts = <LyricsQuery>[query, ...fallbackLyricsQueries(query)];
    for (final attempt in attempts) {
      for (final provider in _providers) {
        final OnlineLyrics found;
        try {
          final result = await provider.lookup(attempt);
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
      if (fallback != null) break;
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

  /// 「换一条」的列表：启用的各家搜到的候选，像的排在前面（[rankCandidates]）。
  /// 某家没问成（网络错误）跳过它，别家的结果照给。一家都没启用是空列表。
  /// 一条都没有、又有谁没问成：抛网络错误，不当成「没有」（和 lookup 记不记
  /// 负缓存是同一个道理）。
  Future<List<LyricsCandidateHit>> candidates(LyricsQuery query) async {
    var unreachable = false;
    final found = <OnlineLyricsCandidate>[];
    for (final provider in _providers) {
      try {
        found.addAll(await provider.candidates(query));
      } on SourceHttpException {
        unreachable = true;
      }
    }
    if (found.isEmpty && unreachable) {
      throw SourceHttpException(yxTr('歌词搜索没问成'));
    }
    return rankCandidates(found, query);
  }

  /// 用户在「换一条」里选了 [hit]：取词、解析、记进缓存——标成手选，盖掉原来
  /// 的自动匹配或「没找到」。之后 [lookup] 命中缓存，不再自动去搜；想回到
  /// 自动匹配用 [forget]（「重新搜索」）。没取到、解不出一行东西返回 null，
  /// 缓存不动。
  Future<Lyrics?> choose(LyricsQuery query, LyricsCandidateHit hit) async {
    final OnlineLyrics? fetched;
    try {
      fetched = await _providerOf(hit.candidate.provider)?.fetch(hit.candidate);
      if (fetched == null) return null;
    } on Object {
      return null; // 取词这一步的网络错误等：当这条没取到
    }
    final chosen = fetched.asManual(hit.candidate.key);
    final Lyrics lyrics;
    try {
      lyrics = await _parse(chosen);
    } on Object {
      return null; // 这份文本解不出东西：当这条没取到
    }
    if (lyrics.isEmpty) return null;
    await _cache.writeHit(query.cacheKey,
        durationMs: query.durationMs, lyrics: chosen);
    return lyrics;
  }

  OnlineLyricsProvider? _providerOf(String id) {
    for (final provider in _providers) {
      if (provider.id == id) return provider;
    }
    return null;
  }
}
