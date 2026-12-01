// QQ 音乐的公开歌词接口（design.md §6.2「在线歌词」，契约见 §13.6）。
//
// 两步：先搜歌拿 songmid，再按 songmid 取歌词。两个接口都是 QQ 音乐网页版
// 自己在用的公开接口，不需要登录；取歌词那个要带 Referer（不带回 -1310）。
// 搜索结果是模糊匹配，得过一遍 lyric_match 的打分再认。中文歌的覆盖面是
// 目前几家里最好的，所以默认排在第一个。
//
// 没有官方文档、随时可能变：所有字段都按「可能没有」来读，形状对不上就当
// 没找到，不抛。
library;

import 'dart:convert';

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
  String get name => 'QQ 音乐';

  Map<String, String> get _headers => {
        'User-Agent': _userAgent,
        'Referer': 'https://y.qq.com/',
      };

  @override
  Future<OnlineLyrics?> lookup(LyricsQuery query) async {
    // 1) 搜歌。
    final search = await _http.get(
      Uri.parse(searchUrl).replace(queryParameters: {
        'cr': '1',
        'format': 'json',
        'p': '1',
        'n': '10',
        'w': query.keyword,
        'grzhcmd': '4',
      }),
      headers: _headers,
    );
    if (search.status != 200) return null;
    final Map<String, dynamic>? root;
    try {
      root = jsonObject(jsonDecode(search.body));
    } on FormatException {
      return null;
    }
    if (root == null || root['code'] != 0) return null;
    final song = jsonField(jsonField(root, 'data'), 'song');
    final best = bestCandidate<dynamic>(
      jsonListField(song, 'list') ?? const [],
      query,
      _describe,
    );
    if (best == null) return null;
    final songmid = jsonString(jsonObject(best)?['songmid']);
    if (songmid.isEmpty) return null;

    // 2) 取歌词。
    final lyric = await _http.get(
      Uri.parse(lyricUrl).replace(queryParameters: {
        'format': 'json',
        'nobase64': '1', // 不加这个 lyric / trans 是 base64
        'songmid': songmid,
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
      );
    } on FormatException {
      return null;
    }
  }

  /// 搜索结果的一条 → 候选。`interval` 是秒；`singer` 是个数组。
  LyricsCandidate _describe(dynamic item) {
    final map = jsonObject(item);
    return LyricsCandidate(
      title: jsonString(map?['songname']),
      artists: [
        for (final s in jsonListField(map, 'singer') ?? const [])
          jsonString(jsonObject(s)?['name']),
      ].where((e) => e.isNotEmpty).toList(),
      album: jsonString(map?['albumname']),
      durationMs: secondsToMs(map?['interval']),
    );
  }
}
