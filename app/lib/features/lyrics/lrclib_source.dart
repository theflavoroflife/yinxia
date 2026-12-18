// LRCLIB 的歌词接口（design.md §6.2「在线歌词」，契约见 §13.6）。
//
// LRCLIB（lrclib.net）是开放社区维护的歌词库：公开 JSON 接口、不用登录，
// 欧美 / 独立音乐覆盖面好，一部分曲目带逐字时间（增强型 LRC）和英译。
// 中文流行歌很少——所以它排在 QQ 音乐后面兜底，而不是反过来。
//
// 两条路，先精确后模糊：
//   1. `/api/get`：艺人、曲名要一字不差（不分大小写），时长 ±2 秒。先带专辑
//      名问一次（更准），404 再不带专辑问一次；
//   2. `/api/search`：模糊搜索，结果过一遍 lyric_match 的打分。
// 只给纯文本（没有时间轴）的条目也收——_service 那头会拿它垫底，前面的源
// 要是给出了带时间轴的就用前面的。
//
// 「换一条」的候选（candidates）来自 `/api/search`：每条结果自带歌词，手选
// 时（fetch）不用再请求。精确匹配（`/api/get`）那一条不进候选列表。
library;

import 'dart:convert';

import '../discover/data/source_http.dart';
import 'lyric_match.dart';
import 'online_lyrics.dart';

class LrclibSource implements OnlineLyricsProvider {
  LrclibSource({required SourceHttpClient http, required String appVersion})
      : _http = http,
        _userAgent = 'Yinxia/$appVersion';

  static const base = 'https://lrclib.net';

  final SourceHttpClient _http;
  final String _userAgent;

  @override
  String get id => 'lrclib';

  @override
  String get name => 'LRCLIB';

  Map<String, String> get _headers => {'User-Agent': _userAgent};

  @override
  Future<OnlineLyrics?> lookup(LyricsQuery query) async {
    // 1) 精确。
    if (query.durationMs > 0) {
      final params = <String, String>{
        'artist_name': query.artist,
        'track_name': query.title,
        'duration': (query.durationMs / 1000).round().toString(),
      };
      if (query.album.isNotEmpty) {
        final withAlbum =
            await _get({...params, 'album_name': query.album}, query);
        if (withAlbum != null) return withAlbum;
      }
      final plain = await _get(params, query);
      if (plain != null) return plain;
      if (query.cleanTitle != query.title) {
        final cleaned = await _get(
          {...params, 'track_name': query.cleanTitle},
          query,
        );
        if (cleaned != null) return cleaned;
      }
    }

    // 2) 模糊。带时间轴的优先；都只有纯文本时才拿纯文本的。
    final hits = await candidates(query);
    final best = bestCandidate(
            hits.where((c) => c.synced == true), query, (c) => c.match) ??
        bestCandidate(hits, query, (c) => c.match);
    if (best == null) return null;
    return fetch(best);
  }

  /// `/api/search` 的结果，每条自带歌词（所以 [OnlineLyricsCandidate.lyrics]
  /// 是现成的，取词不用再请求）。没有歌词的条目不算候选。
  @override
  Future<List<OnlineLyricsCandidate>> candidates(LyricsQuery query) async {
    final hits = await _search(query.title, query.artist);
    final seen = {for (final h in hits) h.key};
    void merge(List<OnlineLyricsCandidate> more) {
      for (final item in more) {
        if (seen.add(item.key)) hits.add(item);
      }
    }

    if (query.cleanTitle != query.title &&
        (hits.isEmpty || bestCandidate(hits, query, (c) => c.match) == null)) {
      merge(await _search(query.cleanTitle, query.artist));
    }
    // 港台/华语/日韩歌在 LRCLIB 中常见「简体歌名 + 英文歌手」（如 笑忘书 / Faye Wong），
    // 按原歌手搜无果且存在跨语种可能时回退到仅主干歌名与歌手英文别名。
    if (needsCrossLanguageArtistFallback(query.artist) &&
        (hits.isEmpty || bestCandidate(hits, query, (c) => c.match) == null)) {
      merge(await _search(query.cleanTitle, ''));
      if (bestCandidate(hits, query, (c) => c.match) == null) {
        for (final alias in artistSearchAliases(query.artist).take(2)) {
          merge(await _search(query.cleanTitle, alias));
          if (bestCandidate(hits, query, (c) => c.match) != null) break;
        }
      }
    }
    return hits;
  }

  Future<List<OnlineLyricsCandidate>> _search(
      String title, String artist) async {
    final search = await _http.get(
      Uri.parse('$base/api/search').replace(queryParameters: {
        if (artist.isNotEmpty) 'artist_name': artist,
        'track_name': title,
      }),
      headers: _headers,
    );
    if (search.status != 200) return const [];
    List<dynamic> items;
    try {
      items = jsonArray(jsonDecode(search.body)) ?? const [];
    } on FormatException {
      return const [];
    }
    final hits = <OnlineLyricsCandidate>[];
    for (final item in items) {
      final candidate = _candidate(item);
      if (candidate != null) hits.add(candidate);
    }
    return hits;
  }

  /// 搜索结果的一条 → 候选；没有歌词的条目是 null。
  OnlineLyricsCandidate? _candidate(dynamic item) {
    final map = jsonObject(item);
    if (map == null || !_hasLyrics(map)) return null;
    final entryId = map['id'];
    final key = entryId == null ? '' : '$entryId';
    return OnlineLyricsCandidate(
      title: jsonString(map['trackName']),
      artists:
          [jsonString(map['artistName'])].where((e) => e.isNotEmpty).toList(),
      album: jsonString(map['albumName']),
      durationMs: secondsToMs(map['duration']),
      key: key,
      provider: id,
      providerName: name,
      synced: jsonString(map['syncedLyrics']).trim().isNotEmpty,
      lyrics: OnlineLyrics(
        provider: id,
        providerName: name,
        text: _firstNonBlank(map['syncedLyrics'], map['plainLyrics']),
        translation: jsonString(map['translatedLyrics']).trim(),
        candidateKey: key,
      ),
    );
  }

  /// 搜索结果里已经带着歌词，不用再请求。
  @override
  Future<OnlineLyrics?> fetch(OnlineLyricsCandidate candidate) async =>
      candidate.lyrics;

  /// `/api/get`：200 是一个对象，404 是没找到。接口按它的规矩匹配（曲名艺人
  /// 一字不差 + 时长 ±2 秒），回来还要再过一遍打分——带专辑那次是靠专辑名
  /// 兜底的，不带的话同名不同人的歌可能撞上来。
  Future<OnlineLyrics?> _get(
      Map<String, String> params, LyricsQuery query) async {
    final response = await _http.get(
      Uri.parse('$base/api/get').replace(queryParameters: params),
      headers: _headers,
    );
    if (response.status != 200) return null;
    try {
      final item = jsonObject(jsonDecode(response.body));
      if (item == null || !_hasLyrics(item)) return null;
      if (matchScore(query, _describe(item)) == null) return null;
      final entryId = item['id'];
      return OnlineLyrics(
        provider: id,
        providerName: name,
        text: _firstNonBlank(item['syncedLyrics'], item['plainLyrics']),
        translation: jsonString(item['translatedLyrics']).trim(),
        candidateKey: entryId == null ? '' : '$entryId',
      );
    } on FormatException {
      return null;
    }
  }

  static bool _hasLyrics(dynamic item) {
    final map = jsonObject(item);
    return _firstNonBlank(map?['syncedLyrics'], map?['plainLyrics']).isNotEmpty;
  }

  /// 增强型 LRC 放在 syncedLyrics 里（`<mm:ss.xx>` 内联）；没有就退纯文本。
  static String _firstNonBlank(Object? a, Object? b) {
    final sa = jsonString(a).trim();
    return sa.isNotEmpty ? sa : jsonString(b).trim();
  }

  /// `/api/get` 的一条结果 → 拿去打分的那一份。`duration` 是秒（浮点）。
  static LyricsCandidate _describe(dynamic item) {
    final map = jsonObject(item);
    final artists = jsonString(map?['artistName']);
    return LyricsCandidate(
      title: jsonString(map?['trackName']),
      artists: artists.isEmpty ? const [] : [artists],
      album: jsonString(map?['albumName']),
      durationMs: secondsToMs(map?['duration']),
    );
  }
}
