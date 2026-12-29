// 免登录多源聚合搜索与直链解析客户端（参考 cheng8214/LenoMusic）。
//
// 安全边界：绝不向任何第三方聚合端点发送用户的 QQ Cookie 或 Google OAuth 令牌。
// 纯 Dart，不直接 import dart:io，通过 [AggregatorHttp] 回调注入网络实现。
library;

import 'dart:convert';

import 'package:yinxia/l10n/yx_l10n.dart';

import 'aggregator_models.dart';

typedef AggHttpGet = Future<({int statusCode, String body})> Function(
  Uri uri,
  Map<String, String> headers,
);

typedef AggHttpPost = Future<({int statusCode, String body})> Function(
  Uri uri,
  Map<String, String> headers,
  String body,
);

class AggregatorClient {
  AggregatorClient({
    required AggHttpGet get,
    required AggHttpPost post,
  })  : _get = get,
        _post = post;

  final AggHttpGet _get;
  final AggHttpPost _post;

  static const _desktopUa =
      'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 '
      '(KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36';
  static const _kuwoSignedUa = 'okhttp/3.10.0';

  /// 酷我签发直链的客户端候选列表（顺序来自 LenoMusic 实测）。
  static const _kuwoSignedSources = <String>[
    'kwplayerhd_ar_4.3.0.8_tianbao_T1A_qirui.apk',
    'kwplayercar_ar_6.0.0.9_B_jiakong_vh.apk',
    'kwplayercar_ar_6.0.1.0_apk_keluze.apk',
    'kwplayer_ar_4.4.2.7_B_nuoweida_vh.apk',
  ];

  static const _playableExts = <String>{
    'flac',
    'mp3',
    'm4a',
    'ogg',
    'wav',
    'ape',
  };

  /// 并发搜索多个免登录音源，单个源失败不影响其他源结果返回。
  Future<List<AggregatorTrack>> search(
    String keyword, {
    Set<AggregatorSource> sources = const {
      AggregatorSource.kuwo,
      AggregatorSource.qq,
      AggregatorSource.yinyueku,
    },
    int limitPerSource = 15,
  }) async {
    final kw = keyword.trim();
    if (kw.isEmpty || sources.isEmpty) return const [];

    final futures = <Future<List<AggregatorTrack>>>[
      if (sources.contains(AggregatorSource.kuwo))
        _safeSearch(() => searchKuwo(kw, limit: limitPerSource)),
      if (sources.contains(AggregatorSource.qq))
        _safeSearch(() => searchQqVkeys(kw, limit: limitPerSource)),
      if (sources.contains(AggregatorSource.yinyueku))
        _safeSearch(() => searchYinyueku(kw, limit: limitPerSource)),
    ];
    final batches = await Future.wait(futures);
    return [for (final b in batches) ...b];
  }

  Future<List<AggregatorTrack>> _safeSearch(
    Future<List<AggregatorTrack>> Function() task,
  ) async {
    try {
      return await task();
    } on Object {
      return const [];
    }
  }

  // —— 1. 酷我 ——

  Future<List<AggregatorTrack>> searchKuwo(String keyword,
      {int limit = 15}) async {
    final uri = Uri.http('www.kuwo.cn', '/search/searchMusicBykeyWord', {
      'vipver': '1',
      'client': 'kt',
      'ft': 'music',
      'cluster': '0',
      'strategy': '2012',
      'encoding': 'utf8',
      'rformat': 'json',
      'mobi': '1',
      'issubtitle': '1',
      'show_copyright_off': '1',
      'pn': '0',
      'rn': '$limit',
      'all': keyword,
    });
    final resp = await _get(uri, {'User-Agent': _desktopUa});
    if (resp.statusCode != 200) return const [];
    return parseKuwoSearch(resp.body);
  }

  static List<AggregatorTrack> parseKuwoSearch(String body) {
    final root = _tryJsonMap(body);
    if (root == null) return const [];
    final items = root['abslist'];
    if (items is! List) return const [];
    final out = <AggregatorTrack>[];
    for (final raw in items) {
      if (raw is! Map) continue;
      final rid =
          (raw['MUSICRID'] ?? '').toString().replaceFirst('MUSIC_', '').trim();
      if (rid.isEmpty) continue;
      final minfo = (raw['MINFO'] ?? '').toString();
      final best = _bestKuwoMinfo(minfo);
      final coverShort = (raw['web_albumpic_short'] ?? '').toString().trim();
      out.add(AggregatorTrack(
        source: AggregatorSource.kuwo,
        id: rid,
        title: (raw['SONGNAME'] ?? '').toString().trim(),
        artist: (raw['ARTIST'] ?? '').toString().trim(),
        album: (raw['ALBUM'] ?? '').toString().trim(),
        durationSec: int.tryParse((raw['DURATION'] ?? '0').toString()) ?? 0,
        ext: best.ext,
        sizeBytes: best.bytes,
        coverUrl: _kuwoCoverUrl(coverShort),
      ));
    }
    return out;
  }

  Future<AggregatorResolved?> resolveKuwoUrl(String rid) async {
    // 先试无损 FLAC，再退 320k MP3 / 128k MP3。
    for (final br in const ['2000kflac', '320kmp3', '128kmp3']) {
      for (final src in _kuwoSignedSources) {
        try {
          final uri = Uri.http('nmobi.kuwo.cn', '/mobi.s', {
            'f': 'web',
            'type': 'convert_url_with_sign',
            'source': src,
            'br': br,
            'rid': rid,
          });
          final resp = await _get(uri, {'User-Agent': _kuwoSignedUa});
          if (resp.statusCode != 200) continue;
          final hit = parseKuwoSignedUrl(resp.body);
          if (hit != null) return hit;
        } on Object {
          continue;
        }
      }
    }
    return null;
  }

  /// 解析酷我 `convert_url_with_sign` 响应，挡掉 6 秒试听提示音（bitrate<=1）与 mflac/mgg 加密档。
  static AggregatorResolved? parseKuwoSignedUrl(String body) {
    final root = _tryJsonMap(body);
    if (root == null) return null;
    if (_intOf(root['code']) != 200) return null;
    final data = root['data'];
    if (data is! Map) return null;
    final url = (data['url'] ?? '').toString().trim();
    if (!url.startsWith('http')) return null;
    final bitrate = _intOf(data['bitrate']);
    if (bitrate <= 1) return null;
    final rawFmt = (data['format'] ?? '').toString().trim().toLowerCase();
    final ext = extFromUrl(url).isNotEmpty ? extFromUrl(url) : rawFmt;
    if (!_playableExts.contains(ext)) return null;
    return AggregatorResolved(
      url: url,
      ext: ext,
      via: 'kuwo',
    );
  }

  // —— 2. QQ 聚合（免登录） ——

  Future<List<AggregatorTrack>> searchQqVkeys(String keyword,
      {int limit = 15}) async {
    final uri = Uri.https('api.vkeys.cn', '/v2/music/tencent', {
      'word': keyword,
      'num': '$limit',
    });
    final resp = await _get(uri, {'User-Agent': _desktopUa});
    if (resp.statusCode != 200) return const [];
    return parseVkeysSearch(resp.body);
  }

  static List<AggregatorTrack> parseVkeysSearch(String body) {
    final root = _tryJsonMap(body);
    if (root == null || _intOf(root['code']) != 200) return const [];
    final items = root['data'];
    if (items is! List) return const [];
    final out = <AggregatorTrack>[];
    for (final raw in items) {
      if (raw is! Map) continue;
      final mid = (raw['mid'] ?? '').toString().trim();
      if (mid.isEmpty) continue;
      var artist = (raw['singer'] ?? '').toString().trim();
      final singerList = raw['singer_list'];
      if (singerList is List && singerList.isNotEmpty) {
        final names = singerList
            .whereType<Map>()
            .map((m) => (m['name'] ?? '').toString().trim())
            .where((n) => n.isNotEmpty)
            .toList();
        if (names.isNotEmpty) artist = names.join(' / ');
      }
      final pay = (raw['pay'] ?? '').toString().trim();
      out.add(AggregatorTrack(
        source: AggregatorSource.qq,
        id: mid,
        title: (raw['song'] ?? '').toString().trim(),
        artist: artist,
        album: (raw['album'] ?? '').toString().trim(),
        durationSec: parseChineseDuration((raw['interval'] ?? '').toString()),
        ext: pay == '免费' ? 'mp3' : '',
        coverUrl: (raw['cover'] ?? '').toString().trim(),
      ));
    }
    return out;
  }

  Future<AggregatorResolved?> resolveQqUrl(AggregatorTrack track) async {
    // ① 优先免登录 FLAC 直链聚合（LenoMusic 实测）
    try {
      final uri = Uri.http('music.xn--q35am7h.site', '/', {
        'api': 'get_song_with_source',
        'id': track.id,
        'source': 'QQ音乐',
      });
      final resp = await _get(uri, {'User-Agent': _desktopUa});
      if (resp.statusCode == 200) {
        final hit = parseQqDirect(resp.body);
        if (hit != null) return hit;
      }
    } on Object {
      // 继续兜底。
    }
    // ② 落月 V2 点歌模式兜底（拒绝 30s 音乐试听）
    final word = '${track.title} ${track.artist}'.trim();
    for (final q in const [10, 9, 8]) {
      try {
        final uri = Uri.https('api.vkeys.cn', '/v2/music/tencent', {
          'word': word,
          'choose': '1',
          'quality': '$q',
        });
        final resp = await _get(uri, {'User-Agent': _desktopUa});
        if (resp.statusCode != 200) continue;
        final hit = parseVkeysChoose(resp.body, expectedMid: track.id);
        if (hit != null) return hit;
      } on Object {
        continue;
      }
    }
    return null;
  }

  static AggregatorResolved? parseQqDirect(String body) {
    final root = _tryJsonMap(body);
    if (root == null) return null;
    final list = root['data'];
    if (list is! List) return null;
    for (final raw in list) {
      if (raw is! Map) continue;
      final url = (raw['url'] ?? '').toString().trim();
      if (!url.startsWith('http')) continue;
      final type = (raw['type'] ?? '').toString().trim().toLowerCase();
      final ext = extFromUrl(url).isNotEmpty ? extFromUrl(url) : type;
      if (!_playableExts.contains(ext)) continue;
      return AggregatorResolved(
        url: url,
        ext: ext,
        sizeBytes: parseSizeBytes((raw['size'] ?? '').toString()),
        via: 'qq-direct',
      );
    }
    return null;
  }

  static AggregatorResolved? parseVkeysChoose(
    String body, {
    String? expectedMid,
  }) {
    final root = _tryJsonMap(body);
    if (root == null || _intOf(root['code']) != 200) return null;
    final data = root['data'];
    if (data is! Map) return null;
    final url = (data['url'] ?? '').toString().trim();
    final quality = (data['quality'] ?? '').toString().trim();
    if (!url.startsWith('http') || quality == '音乐试听') return null;
    final gotMid = (data['mid'] ?? '').toString().trim();
    if (expectedMid != null &&
        expectedMid.isNotEmpty &&
        gotMid.isNotEmpty &&
        gotMid != expectedMid) {
      return null;
    }
    final ext = extFromUrl(url);
    return AggregatorResolved(
      url: url,
      ext: ext.isEmpty ? 'mp3' : ext,
      sizeBytes: parseSizeBytes((data['size'] ?? '').toString()),
      via: 'vkeys-v2',
    );
  }

  // —— 3. 音乐库（yinyueku.cn / MKOnlinePlayer） ——

  Future<List<AggregatorTrack>> searchYinyueku(String keyword,
      {int limit = 15}) async {
    final uri = Uri.http('yinyueku.cn', '/api.php');
    final body = _formEncode({
      'types': 'search',
      'count': '$limit',
      'pages': '1',
      'name': keyword,
    });
    final resp = await _post(
      uri,
      {
        'User-Agent': _desktopUa,
        'Content-Type': 'application/x-www-form-urlencoded',
      },
      body,
    );
    if (resp.statusCode != 200) return const [];
    return parseYinyuekuSearch(resp.body);
  }

  static List<AggregatorTrack> parseYinyuekuSearch(String body) {
    Object? decoded;
    try {
      decoded = jsonDecode(body);
    } on Object {
      return const [];
    }
    if (decoded is! List) return const [];
    final out = <AggregatorTrack>[];
    for (final raw in decoded) {
      if (raw is! Map) continue;
      final sid = (raw['id'] ?? '').toString().trim();
      final usrc = (raw['source'] ?? '').toString().trim();
      if (sid.isEmpty || usrc.isEmpty) continue;
      final sign = (raw['sign'] ?? '').toString().trim();
      final lyricId = (raw['lyric_id'] ?? sid).toString().trim();
      final artistList = raw['artist'];
      final artist = artistList is List
          ? artistList
              .map((e) => e.toString().trim())
              .where((s) => s.isNotEmpty)
              .join(' / ')
          : artistList?.toString() ?? '';
      out.add(AggregatorTrack(
        source: AggregatorSource.yinyueku,
        id: '$usrc#$sid',
        title: (raw['name'] ?? '').toString().trim(),
        artist: artist,
        album: (raw['album'] ?? '').toString().trim(),
        extra: {
          'usrc': usrc,
          'sid': sid,
          'sign': sign,
          'lyricId': lyricId,
        },
      ));
    }
    return out;
  }

  Future<AggregatorResolved?> resolveYinyuekuUrl(AggregatorTrack track) async {
    final usrc = track.extra['usrc'] ?? '';
    final sid = track.extra['sid'] ?? '';
    final sign = track.extra['sign'] ?? '';
    if (usrc == 'netease' && sid.isNotEmpty) {
      final jf = await _resolveNeteaseJfjt(sid);
      if (jf != null) return jf;
    }
    if (usrc.isNotEmpty && sid.isNotEmpty && sign.isNotEmpty) {
      try {
        final uri = Uri.http('yinyueku.cn', '/api.php');
        final body = _formEncode({
          'types': 'url',
          'id': sid,
          'source': usrc,
          'sign': sign,
        });
        final resp = await _post(
          uri,
          {
            'User-Agent': _desktopUa,
            'Content-Type': 'application/x-www-form-urlencoded',
          },
          body,
        );
        if (resp.statusCode == 200) {
          final root = _tryJsonMap(resp.body);
          final url = (root?['url'] ?? '').toString().trim();
          if (url.startsWith('http')) {
            final ext = extFromUrl(url);
            return AggregatorResolved(
              url: url,
              ext: ext.isEmpty ? 'mp3' : ext,
              via: 'yinyueku',
            );
          }
        }
      } on Object {
        // 忽略并走兜底。
      }
    }
    if (usrc == 'netease' && sid.isNotEmpty) {
      return _resolveNeteaseHaitangw(sid);
    }
    return null;
  }

  Future<AggregatorResolved?> _resolveNeteaseJfjt(String songId) async {
    try {
      final uri = Uri.https('dm.jfjt.cc', '/Song_V1');
      final body = _formEncode({
        'url': songId,
        'level': 'jymaster',
        'type': 'json',
      });
      final resp = await _post(
        uri,
        {
          'User-Agent': _desktopUa,
          'Referer': 'https://dm.jfjt.cc/',
          'Content-Type': 'application/x-www-form-urlencoded',
        },
        body,
      );
      if (resp.statusCode != 200) return null;
      return parseJfjt(resp.body);
    } on Object {
      return null;
    }
  }

  static AggregatorResolved? parseJfjt(String body) {
    final root = _tryJsonMap(body);
    if (root == null || _intOf(root['status']) != 200) return null;
    final data = root['data'];
    if (data is! Map) return null;
    final url = (data['url'] ?? '').toString().trim();
    if (!url.startsWith('http')) return null;
    final ext = extFromUrl(url);
    return AggregatorResolved(
      url: url,
      ext: ext.isEmpty ? 'flac' : ext,
      sizeBytes: parseSizeBytes((data['size'] ?? '').toString()),
      via: 'jfjt',
    );
  }

  Future<AggregatorResolved?> _resolveNeteaseHaitangw(String songId) async {
    try {
      final uri = Uri.https('musicapi.haitangw.net', '/music/wy.php', {
        'id': songId,
        'level': 'jymaster',
        'type': 'json',
      });
      final resp = await _get(uri, {'User-Agent': _desktopUa});
      if (resp.statusCode != 200) return null;
      final root = _tryJsonMap(resp.body);
      final data = root?['data'];
      final url = data is Map ? (data['url'] ?? '').toString().trim() : '';
      if (!url.startsWith('http')) return null;
      final ext = extFromUrl(url);
      return AggregatorResolved(
        url: url,
        ext: ext.isEmpty ? 'mp3' : ext,
        via: 'haitangw',
      );
    } on Object {
      return null;
    }
  }

  /// 统一解析入口（供「试听播放」和「下载」共用）。
  Future<AggregatorResolved> resolveUrl(AggregatorTrack track) async {
    if (track.directUrl.startsWith('http')) {
      final ext = extFromUrl(track.directUrl);
      return AggregatorResolved(
        url: track.directUrl,
        ext: ext.isEmpty ? 'mp3' : ext,
        sizeBytes: track.sizeBytes,
        via: track.source.code,
      );
    }
    final hit = switch (track.source) {
      AggregatorSource.kuwo => await resolveKuwoUrl(track.id),
      AggregatorSource.qq => await resolveQqUrl(track),
      AggregatorSource.yinyueku => await resolveYinyuekuUrl(track),
    };
    if (hit == null) {
      throw AggregatorException(
        yxTr('未能获取播放/下载直链（该音源可能受限或暂时不可用）'),
      );
    }
    return hit;
  }

  /// 按音源尝试拉取 LRC 歌词（失败返回 null，不阻断播放/下载）。
  Future<String?> fetchLyrics(AggregatorTrack track) async {
    if (track.source == AggregatorSource.yinyueku) {
      final usrc = track.extra['usrc'] ?? '';
      final sid = track.extra['sid'] ?? '';
      final sign = track.extra['sign'] ?? '';
      final lyricId = track.extra['lyricId'] ?? sid;
      if (usrc.isEmpty || sid.isEmpty || sign.isEmpty) return null;
      try {
        final resp = await _post(
          Uri.http('yinyueku.cn', '/api.php'),
          {
            'User-Agent': _desktopUa,
            'Content-Type': 'application/x-www-form-urlencoded',
          },
          _formEncode({
            'types': 'lyric',
            'id': lyricId,
            'source': usrc,
            'song': sid,
            'sign': sign,
          }),
        );
        if (resp.statusCode != 200) return null;
        final root = _tryJsonMap(resp.body);
        final lyric = (root?['lyric'] ?? '').toString().trim();
        return lyric.isEmpty ? null : lyric;
      } on Object {
        return null;
      }
    }
    return null;
  }

  // —— 工具函数 ——

  static String extFromUrl(String url) {
    var low = url.toLowerCase();
    final q = low.indexOf('?');
    if (q >= 0) low = low.substring(0, q);
    for (final ext in _playableExts) {
      if (low.endsWith('.$ext')) return ext;
    }
    return '';
  }

  static int parseSizeBytes(String raw) {
    final s = raw.trim().toLowerCase();
    if (s.isEmpty) return 0;
    double factor = 1;
    String numPart = s;
    if (s.endsWith('gb')) {
      factor = 1073741824;
      numPart = s.substring(0, s.length - 2);
    } else if (s.endsWith('mb')) {
      factor = 1048576;
      numPart = s.substring(0, s.length - 2);
    } else if (s.endsWith('kb')) {
      factor = 1024;
      numPart = s.substring(0, s.length - 2);
    } else if (s.endsWith('b')) {
      factor = 1;
      numPart = s.substring(0, s.length - 1);
    }
    final v = double.tryParse(numPart.trim());
    if (v == null || v <= 0) return 0;
    return (v * factor).round();
  }

  static int parseChineseDuration(String raw) {
    final t = raw.trim();
    if (t.isEmpty) return 0;
    final mIdx = t.indexOf('分');
    if (mIdx >= 0) {
      final mins = int.tryParse(t.substring(0, mIdx).trim()) ?? 0;
      final secStr = t.substring(mIdx + 1).replaceAll('秒', '').trim();
      final secs = int.tryParse(secStr) ?? 0;
      return mins * 60 + secs;
    }
    final cIdx = t.indexOf(':');
    if (cIdx >= 0) {
      final mins = int.tryParse(t.substring(0, cIdx).trim()) ?? 0;
      final secs = int.tryParse(t.substring(cIdx + 1).trim()) ?? 0;
      return mins * 60 + secs;
    }
    return int.tryParse(t) ?? 0;
  }

  static String _kuwoCoverUrl(String shortPath) {
    var s = shortPath.trim();
    if (s.isEmpty) return '';
    if (s.startsWith('http://') || s.startsWith('https://')) return s;
    if (s.startsWith('120/')) s = '500/${s.substring(4)}';
    return 'https://img2.kuwo.cn/star/albumcover/$s';
  }

  static ({String ext, int bytes}) _bestKuwoMinfo(String minfo) {
    var bestBytes = 0;
    var bestExt = '';
    for (final part in minfo.split(';')) {
      final sizeStr = _kuwoField(part, 'size');
      final fmt = _kuwoField(part, 'format').toLowerCase();
      final bytes = parseSizeBytes(sizeStr);
      if (bytes > bestBytes && _playableExts.contains(fmt)) {
        bestBytes = bytes;
        bestExt = fmt;
      }
    }
    return (ext: bestExt, bytes: bestBytes);
  }

  static String _kuwoField(String text, String key) {
    final needle = '$key:';
    final pos = text.indexOf(needle);
    if (pos < 0) return '';
    final start = pos + needle.length;
    var end = text.length;
    final comma = text.indexOf(',', start);
    final semi = text.indexOf(';', start);
    if (comma >= 0 && comma < end) end = comma;
    if (semi >= 0 && semi < end) end = semi;
    return text.substring(start, end).trim();
  }

  static String _formEncode(Map<String, String> params) => params.entries
      .map((e) =>
          '${Uri.encodeQueryComponent(e.key)}=${Uri.encodeQueryComponent(e.value)}')
      .join('&');

  static Map<String, dynamic>? _tryJsonMap(String body) {
    try {
      final d = jsonDecode(body);
      return d is Map<String, dynamic> ? d : null;
    } on Object {
      return null;
    }
  }

  static int _intOf(Object? v) {
    if (v is int) return v;
    if (v is num) return v.toInt();
    return int.tryParse(v?.toString() ?? '') ?? 0;
  }
}
