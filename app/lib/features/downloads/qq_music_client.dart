// QQ 音乐纯 Dart 搜歌 / 取链 / 音质降级 / 歌词客户端（docs/mobile-downloader-design.md §4.1）。
//
// 纯 Dart，不直接 import dart:io：网络层通过 [QqHttpPost] / [QqHttpGet] 注入，
// 默认在原生端经 qq_music_http_io.dart（dart:io HttpClient + 应用代理）驱动。
library;

import 'dart:convert';
import 'dart:math';

import 'package:yinxia/l10n/yx_l10n.dart';

import 'qq_music_sign.dart';

/// QQ 音乐下载音质档位（顺序从高到低，用于自动降级）。
enum QqAudioQuality {
  flac(code: 'flac', prefix: 'F000', ext: 'flac', label: '无损 FLAC'),
  mp3320(code: 'mp3_320', prefix: 'M800', ext: 'mp3', label: '高品 320k MP3'),
  m4a128(code: 'm4a_128', prefix: 'C400', ext: 'm4a', label: '标准 128k M4A');

  const QqAudioQuality({
    required this.code,
    required this.prefix,
    required this.ext,
    required this.label,
  });

  final String code;
  final String prefix;
  final String ext;
  final String label;

  static QqAudioQuality fromCode(String? code) => switch (code) {
        'mp3_320' => QqAudioQuality.mp3320,
        'm4a_128' => QqAudioQuality.m4a128,
        _ => QqAudioQuality.flac,
      };

  /// 按当前首选音质生成尝试顺序（允许降级时只降不升）。
  List<QqAudioQuality> fallbackChain({required bool autoDowngrade}) {
    if (!autoDowngrade) return [this];
    final start = QqAudioQuality.values.indexOf(this);
    return QqAudioQuality.values.sublist(start);
  }
}

/// 搜歌返回的一条歌曲摘要。
class QqSongResult {
  const QqSongResult({
    required this.songMid,
    required this.mediaMid,
    required this.title,
    required this.artist,
    required this.album,
    required this.durationSec,
    required this.sizeFlac,
    required this.size320,
    required this.size128,
    this.albumMid = '',
  });

  final String songMid;
  final String mediaMid;
  final String title;
  final String artist;
  final String album;
  final int durationSec;
  final int sizeFlac;
  final int size320;
  final int size128;
  final String albumMid;

  /// 文件名基准（无扩展名）：`歌手 - 歌名`。
  String get fileStem => sanitizeAudioFileName(artist, title);

  String fileNameFor(QqAudioQuality quality) => '$fileStem.${quality.ext}';

  String get lrcFileName => '$fileStem.lrc';

  int sizeFor(QqAudioQuality quality) => switch (quality) {
        QqAudioQuality.flac => sizeFlac,
        QqAudioQuality.mp3320 => size320,
        QqAudioQuality.m4a128 => size128,
      };

  /// 曲目封面的公开地址（有 albumMid 时可用）。
  String? get coverUrl => albumMid.isEmpty
      ? null
      : 'https://y.gtimg.cn/music/photo_new/T002R300x300M000$albumMid.jpg';
}

/// 解析得到的下载直链（含实际命中的音质与是否发生降级）。
class QqResolvedUrl {
  const QqResolvedUrl({
    required this.url,
    required this.quality,
    required this.downgraded,
  });

  final String url;
  final QqAudioQuality quality;
  final bool downgraded;
}

class QqApiException implements Exception {
  const QqApiException(this.message, {this.authRequired = false});

  final String message;
  final bool authRequired;

  @override
  String toString() => message;
}

typedef QqHttpPost = Future<({int statusCode, String body})> Function(
  Uri uri,
  Map<String, String> headers,
  String body,
);

typedef QqHttpGet = Future<({int statusCode, String body})> Function(
  Uri uri,
  Map<String, String> headers,
);

/// QQ 音乐纯 Dart 客户端。
class QqMusicClient {
  QqMusicClient({
    required QqHttpPost post,
    required QqHttpGet get,
    Uri? musicsEndpoint,
    DateTime Function()? now,
    Random? random,
  })  : _post = post,
        _get = get,
        _musicsEndpoint =
            musicsEndpoint ?? Uri.https('u6.y.qq.com', '/cgi-bin/musics.fcg'),
        _now = now ?? DateTime.now,
        _random = random ?? Random();

  final QqHttpPost _post;
  final QqHttpGet _get;
  final Uri _musicsEndpoint;
  final DateTime Function() _now;
  final Random _random;

  static const _defaultUserAgent =
      'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 '
      '(KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36';

  static const _defaultSip = 'https://isure.stream.qqmusic.qq.com/';

  Map<String, String> _headers(String cookie) => {
        'User-Agent': _defaultUserAgent,
        'Referer': 'https://y.qq.com/',
        'Origin': 'https://y.qq.com',
        'Accept': 'application/json',
        'Content-Type': 'application/json; charset=utf-8',
        if (cookie.isNotEmpty) 'Cookie': cookie,
      };

  String _guid() =>
      '${1000000000 + _random.nextInt(999999999)}${_random.nextInt(10)}';

  Map<String, dynamic> _comm({
    required int ct,
    required int cv,
    required String cookie,
    required String guid,
  }) =>
      {
        'ct': ct,
        'cv': cv,
        'format': 'json',
        'uin': normalizeQqUin(cookie),
        'platform': 'yqq.json',
        'g_tk_new_20200303': calculateQqGtk(cookie),
        'g_tk': calculateQqGtk(cookie),
        'needNewCode': 0,
        'guid': guid,
      };

  Future<Map<String, dynamic>> _callMusics(
    Map<String, dynamic> payload, {
    String cookie = '',
  }) async {
    final cleanedCookie = cleanQqCookie(cookie);
    final plain = jsonEncode(payload);
    final sign = qqMusicZzcSign(plain);
    final uri = _musicsEndpoint.replace(queryParameters: {
      'sign': sign,
      '_': '${_now().millisecondsSinceEpoch}',
    });
    final response = await _post(uri, _headers(cleanedCookie), plain);
    if (response.statusCode != 200) {
      throw QqApiException(
        yxTr('QQ 音乐接口请求失败（HTTP {status}）', {'status': response.statusCode}),
      );
    }
    final decoded = jsonDecode(response.body);
    if (decoded is! Map<String, dynamic>) {
      throw QqApiException(yxTr('QQ 音乐接口返回格式异常'));
    }
    return decoded;
  }

  /// 搜索歌曲（`ct=19, cv=1859`，免 Cookie 亦可返回完整曲目与各音质大小）。
  Future<List<QqSongResult>> searchSongs(
    String keyword, {
    String cookie = '',
    int page = 1,
    int limit = 25,
  }) async {
    final q = keyword.trim();
    if (q.isEmpty) return const [];
    final guid = _guid();
    final json = await _callMusics(
      {
        'comm': _comm(ct: 19, cv: 1859, cookie: cookie, guid: guid),
        'req_1': {
          'module': 'music.search.SearchCgiService',
          'method': 'DoSearchForQQMusicDesktop',
          'param': {
            'query': q,
            'num_per_page': limit.clamp(1, 50),
            'page_num': page < 1 ? 1 : page,
            'search_type': 0,
          },
        },
      },
      cookie: cookie,
    );
    final req1 = json['req_1'];
    if (req1 is! Map || req1['code'] != 0) {
      throw QqApiException(yxTr('搜索歌曲失败，请稍后重试'));
    }
    final list = (((req1['data'] as Map?)?['body'] as Map?)?['song']
            as Map?)?['list'] as List? ??
        const [];
    final results = <QqSongResult>[];
    for (final raw in list) {
      if (raw is! Map) continue;
      final mid = (raw['mid'] ?? '').toString().trim();
      if (mid.isEmpty) continue;
      final file = raw['file'] is Map ? raw['file'] as Map : const {};
      final mediaMid = (file['media_mid'] ?? '').toString().trim();
      final singers = (raw['singer'] as List? ?? const [])
          .whereType<Map>()
          .map((s) => (s['name'] ?? '').toString().trim())
          .where((n) => n.isNotEmpty)
          .join(' / ');
      final album = raw['album'] is Map ? raw['album'] as Map : const {};
      results.add(QqSongResult(
        songMid: mid,
        mediaMid: mediaMid.isEmpty ? mid : mediaMid,
        title: (raw['title'] ?? raw['name'] ?? '').toString().trim(),
        artist: singers,
        album: (album['title'] ?? album['name'] ?? '').toString().trim(),
        albumMid: (album['mid'] ?? '').toString().trim(),
        durationSec: _intOf(raw['interval']),
        sizeFlac: _intOf(file['size_flac']),
        size320: _intOf(file['size_320mp3']),
        size128: _intOf(file['size_128mp3']),
      ));
    }
    return results;
  }

  /// 校验当前 Cookie 是否仍能通过 `vkey` 登录态鉴权（`code == 0` 视为已登录）。
  Future<bool> validateCookie(String cookie) async {
    final cleaned = cleanQqCookie(cookie);
    if (!hasQqLoginCredential(cleaned)) return false;
    final guid = _guid();
    final json = await _callMusics(
      {
        'comm': _comm(ct: 24, cv: 0, cookie: cleaned, guid: guid),
        'req_0': {
          'module': 'vkey.GetVkeyServer',
          'method': 'CgiGetVkey',
          'param': {
            'guid': guid,
            'songmid': ['0039MnYb0qxYhV'],
            'songtype': [0],
            'uin': normalizeQqUin(cleaned),
            'loginflag': 1,
            'platform': '20',
            'filename': ['C400003Qui1q2u1Zho.m4a'],
          },
        },
      },
      cookie: cleaned,
    );
    final req0 = json['req_0'];
    if (req0 is! Map) return false;
    final code = _intOf(req0['code']);
    return code == 0;
  }

  /// 解析歌曲的真实下载直链；支持从首选音质自动降级（FLAC → 320k MP3 → 128k M4A）。
  Future<QqResolvedUrl> resolveDownloadUrl(
    QqSongResult song, {
    required QqAudioQuality preferredQuality,
    required String cookie,
    bool autoDowngrade = true,
  }) async {
    final cleaned = cleanQqCookie(cookie);
    if (!hasQqLoginCredential(cleaned)) {
      throw QqApiException(
        yxTr('请先登录 QQ 音乐账号后再下载'),
        authRequired: true,
      );
    }

    final chain = preferredQuality.fallbackChain(autoDowngrade: autoDowngrade);
    var sawAuthExpired = false;
    for (final q in chain) {
      // 如果搜索元数据明确标明该音质大小为 0 且允许降级，直接跳过省一次请求。
      final expectedSize = song.sizeFor(q);
      if (expectedSize == 0 && autoDowngrade && q != chain.last) {
        continue;
      }
      final result = await _requestSingleVkey(
        song: song,
        quality: q,
        cookie: cleaned,
      );
      if (result.authExpired) {
        sawAuthExpired = true;
        break;
      }
      if (result.url != null) {
        return QqResolvedUrl(
          url: result.url!,
          quality: q,
          downgraded: q != preferredQuality,
        );
      }
    }

    if (sawAuthExpired) {
      throw QqApiException(
        yxTr('QQ 音乐登录已过期，请重新登录'),
        authRequired: true,
      );
    }
    throw QqApiException(
      autoDowngrade
          ? yxTr('未能获取该曲目的下载地址（可能需要绿钻或受版权限制）')
          : yxTr('该曲目无所选音质或账号无权下载（可开启自动降级重试）'),
    );
  }

  Future<({String? url, bool authExpired})> _requestSingleVkey({
    required QqSongResult song,
    required QqAudioQuality quality,
    required String cookie,
  }) async {
    final guid = _guid();
    final fileMid = song.mediaMid.isNotEmpty ? song.mediaMid : song.songMid;
    final remoteName = '${quality.prefix}$fileMid.${quality.ext}';
    final json = await _callMusics(
      {
        'comm': _comm(ct: 24, cv: 0, cookie: cookie, guid: guid),
        'req_0': {
          'module': 'vkey.GetVkeyServer',
          'method': 'CgiGetVkey',
          'param': {
            'guid': guid,
            'songmid': [song.songMid],
            'songtype': [0],
            'uin': normalizeQqUin(cookie),
            'loginflag': 1,
            'platform': '20',
            'filename': [remoteName],
          },
        },
      },
      cookie: cookie,
    );
    final req0 = json['req_0'];
    if (req0 is! Map) return (url: null, authExpired: false);
    final code = _intOf(req0['code']);
    if (code == 1000 || code == 104003) {
      return (url: null, authExpired: true);
    }
    final data = req0['data'];
    if (data is! Map) return (url: null, authExpired: false);
    final infos = data['midurlinfo'];
    if (infos is! List || infos.isEmpty || infos.first is! Map) {
      return (url: null, authExpired: false);
    }
    final purl = (infos.first['purl'] ?? '').toString().trim();
    if (purl.isEmpty) return (url: null, authExpired: false);
    if (purl.startsWith('http://') || purl.startsWith('https://')) {
      return (url: purl, authExpired: false);
    }
    final sips = (data['sip'] as List? ?? const [])
        .map((e) => e.toString().trim())
        .where((e) => e.startsWith('https://') || e.startsWith('http://'))
        .toList();
    var base = sips.isNotEmpty ? sips.first : _defaultSip;
    if (base.startsWith('http://')) {
      base = 'https://${base.substring(7)}';
    }
    if (!base.endsWith('/')) base = '$base/';
    return (url: '$base$purl', authExpired: false);
  }

  /// 按 `songmid` 拉取同步歌词（公开接口，失败返回 null，不阻断音频下载）。
  Future<String?> fetchLyrics(String songMid, {String cookie = ''}) async {
    if (songMid.trim().isEmpty) return null;
    try {
      final uri = Uri.https(
        'c.y.qq.com',
        '/lyric/fcgi-bin/fcg_query_lyric_new.fcg',
        {
          'songmid': songMid,
          'format': 'json',
          'nobase64': '1',
          'g_tk': '${calculateQqGtk(cleanQqCookie(cookie))}',
        },
      );
      final resp = await _get(uri, {
        'User-Agent': _defaultUserAgent,
        'Referer': 'https://y.qq.com/',
        if (cookie.trim().isNotEmpty) 'Cookie': cleanQqCookie(cookie),
      });
      if (resp.statusCode != 200) return null;
      final parsed = jsonDecode(resp.body);
      if (parsed is! Map) return null;
      final lyric = (parsed['lyric'] ?? '').toString().trim();
      if (lyric.isEmpty) return null;
      return _unescapeHtmlEntities(lyric);
    } on Object {
      return null;
    }
  }

  static int _intOf(Object? v) {
    if (v is int) return v;
    if (v is num) return v.toInt();
    return int.tryParse(v?.toString() ?? '') ?? 0;
  }

  static String _unescapeHtmlEntities(String text) => text
      .replaceAll('&apos;', "'")
      .replaceAll('&quot;', '"')
      .replaceAll('&amp;', '&')
      .replaceAll('&lt;', '<')
      .replaceAll('&gt;', '>')
      .replaceAll('&#10;', '\n')
      .replaceAll('&#13;', '\r')
      .replaceAll('&#39;', "'")
      .replaceAll('&#32;', ' ');
}
