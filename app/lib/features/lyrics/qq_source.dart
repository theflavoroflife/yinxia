// QQ 音乐的公开歌词接口（design.md §6.2「在线歌词」，契约见 §13.6）。
//
// 两步：先搜歌拿 songmid，再按 songmid 取歌词。两个接口都是 QQ 音乐网页版
// 自己在用的公开接口，不需要登录；取歌词那个要带 Referer（不带回 -1310）。
// 搜索结果是模糊匹配，得过一遍 lyric_match 的打分再认。中文歌的覆盖面是
// 目前几家里最好的，所以默认排在第一个。
//
// 自动匹配挑错了，用户可以在「换一条」里从同一次搜索的结果（candidates）
// 里手选一条，按 songmid 取词（fetch）——不用再搜一遍。
//
// 没有官方文档、随时可能变：所有字段都按「可能没有」来读，形状对不上就当
// 没找到，不抛。
library;

import 'dart:convert';

import 'package:yinxia/l10n/yx_l10n.dart';

import '../discover/data/source_http.dart';
import 'lyric_match.dart';
import 'online_lyrics.dart';

class QqLyricsSource implements OnlineLyricsProvider {
  QqLyricsSource({required SourceHttpClient http, required String appVersion})
      : _http = http,
        _userAgent = 'Yinxia/$appVersion';

  static const searchUrl = 'https://c.y.qq.com/soso/fcgi-bin/client_search_cp';
  static const lyricUrl =
      'https://c.y.qq.com/lyric/fcgi-bin/fcg_query_lyric_new.fcg';

  final SourceHttpClient _http;
  final String _userAgent;

  @override
  String get id => 'qq';

  @override
  String get name => yxTr('QQ 音乐');

  Map<String, String> get _headers => {
        'User-Agent': _userAgent,
        'Referer': 'https://y.qq.com/',
      };

  @override
  Future<OnlineLyrics?> lookup(LyricsQuery query) async {
    final best = bestCandidate(await candidates(query), query, _describe);
    return best == null ? null : fetch(best);
  }

  @override
  Future<List<OnlineLyricsCandidate>> candidates(LyricsQuery query) async {
    final hits = await _search(query.keyword);
    // 带版本后缀（如「暗涌 MTV版」）首搜无命中时，用洗干净的主干歌名再搜一次并去重合并。
    if (query.cleanTitle != query.title &&
        (hits.isEmpty || bestCandidate(hits, query, _describe) == null)) {
      final seen = {for (final h in hits) h.key};
      for (final item in await _search(query.cleanKeyword)) {
        if (seen.add(item.key)) hits.add(item);
      }
    }
    return hits;
  }

  Future<List<OnlineLyricsCandidate>> _search(String keyword) async {
    final search = await _http.get(
      Uri.parse(searchUrl).replace(queryParameters: {
        'cr': '1',
        'format': 'json',
        'p': '1',
        'n': '10',
        'w': keyword,
        'grzhcmd': '4',
      }),
      headers: _headers,
    );
    if (search.status != 200) return const [];
    final Map<String, dynamic>? root;
    try {
      root = jsonObject(jsonDecode(search.body));
    } on FormatException {
      return const [];
    }
    if (root == null || root['code'] != 0) return const [];
    final song = jsonField(jsonField(root, 'data'), 'song');
    final hits = <OnlineLyricsCandidate>[];
    for (final item in jsonListField(song, 'list') ?? const []) {
      // 没有 songmid 的取不了词，不算候选。
      final candidate = _candidate(item);
      if (candidate.key.isNotEmpty) hits.add(candidate);
    }
    return hits;
  }

  /// 搜歌结果的一条 → 候选。
  OnlineLyricsCandidate _candidate(dynamic item) {
    final map = jsonObject(item);
    final songmid = jsonString(map?['songmid']);
    return OnlineLyricsCandidate(
      title: jsonString(map?['songname']),
      artists: [
        for (final s in jsonListField(map, 'singer') ?? const [])
          jsonString(jsonObject(s)?['name']),
      ].where((e) => e.isNotEmpty).toList(),
      album: jsonString(map?['albumname']),
      durationMs: secondsToMs(map?['interval']),
      key: songmid,
      provider: id,
      providerName: name,
    );
  }

  @override
  Future<OnlineLyrics?> fetch(OnlineLyricsCandidate candidate) async {
    final lyric = await _http.get(
      Uri.parse(lyricUrl).replace(queryParameters: {
        'format': 'json',
        'nobase64': '1', // 不加这个 lyric / trans 是 base64
        'songmid': candidate.key,
      }),
      headers: _headers,
    );
    if (lyric.status != 200) return null;
    try {
      final data = jsonObject(jsonDecode(lyric.body));
      if (data == null || data['code'] != 0) return null;
      final text = jsonString(data['lyric']).trim();
      if (text.isEmpty) return null;
      return OnlineLyrics(
        provider: id,
        providerName: name,
        text: text,
        translation: jsonString(data['trans']).trim(),
        candidateKey: candidate.key,
      );
    } on FormatException {
      return null;
    }
  }

  /// 候选 → 拿去打分的那一份。
  LyricsCandidate _describe(OnlineLyricsCandidate candidate) => candidate.match;
}
