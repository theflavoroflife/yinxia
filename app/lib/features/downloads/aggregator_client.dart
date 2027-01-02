// 免登录多源聚合搜索与直链解析客户端（参考 cheng8214/LenoMusic）。
//
// 安全边界：绝不向任何第三方聚合端点发送用户的 QQ Cookie 或 Google OAuth 令牌。
// 纯 Dart，不直接 import dart:io，通过 [AggregatorHttp] 回调注入网络实现。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:yinxia/l10n/yx_l10n.dart';

import 'aggregator_models.dart';
import 'qq_music_sign.dart';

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
    AggHttpPost? proxyPost,
  })  : _get = get,
        _post = post,
        _proxyPost = proxyPost ?? post;

  final AggHttpGet _get;
  final AggHttpPost _post;
  final AggHttpPost _proxyPost;

  static const _desktopUa =
      'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 '
      '(KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36';
  static const _kuwoSignedUa = 'okhttp/3.10.0';
  static const _resolveTimeout = Duration(seconds: 5);
  static const _fallbackTimeout = Duration(seconds: 3);

  /// 对冷启动/偶发丢包敏感的主解析接口：限时执行，超时或抛异常时自动重试一次。
  Future<T?> _tryWithRetry<T>(
    Future<T?> Function() fn, {
    Duration timeout = _resolveTimeout,
    int attempts = 2,
  }) async {
    for (var i = 0; i < attempts; i++) {
      try {
        final result = await fn().timeout(timeout);
        if (result != null) return result;
        // 明确返回 null（如 200 但受限/无链）不必重复打。
        return null;
      } on Object {
        if (i + 1 >= attempts) return null;
      }
    }
    return null;
  }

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

  /// 并发搜索多个免登录音源，单个源超时（6 秒）或失败不影响其他源结果返回。
  Future<List<AggregatorTrack>> search(
    String keyword, {
    Set<AggregatorSource> sources = const {
      AggregatorSource.qq,
      AggregatorSource.netease,
      AggregatorSource.kugou,
      AggregatorSource.kuwo,
      AggregatorSource.bilibili,
      AggregatorSource.youtube,
    },
    int limitPerSource = 15,
  }) async {
    final kw = keyword.trim();
    if (kw.isEmpty || sources.isEmpty) return const [];

    final futures = <Future<List<AggregatorTrack>>>[
      if (sources.contains(AggregatorSource.qq))
        _safeSearch(() => searchQq(kw, limit: limitPerSource)),
      if (sources.contains(AggregatorSource.netease))
        _safeSearch(() => searchNetease(kw, limit: limitPerSource)),
      if (sources.contains(AggregatorSource.kugou))
        _safeSearch(() => searchKugou(kw, limit: limitPerSource)),
      if (sources.contains(AggregatorSource.kuwo))
        _safeSearch(() => searchKuwo(kw, limit: limitPerSource)),
      if (sources.contains(AggregatorSource.yinyueku))
        _safeSearch(() => searchYinyueku(kw, limit: limitPerSource)),
      if (sources.contains(AggregatorSource.bilibili))
        _safeSearch(() => searchBilibili(kw, limit: limitPerSource)),
      if (sources.contains(AggregatorSource.youtube))
        _safeSearch(() => searchYoutube(kw, limit: limitPerSource)),
    ];
    final batches = await Future.wait(futures);
    return [for (final b in batches) ...b];
  }

  Future<List<AggregatorTrack>> _safeSearch(
    Future<List<AggregatorTrack>> Function() task,
  ) async {
    try {
      return await task().timeout(const Duration(seconds: 6));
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
          final resp = await _get(uri, {'User-Agent': _kuwoSignedUa})
              .timeout(_fallbackTimeout);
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

  // —— 2. QQ 聚合（免登录：优先官方 ct=19 搜歌 + 第三方无 Cookie FLAC 直链） ——

  Future<List<AggregatorTrack>> searchQq(String keyword,
      {int limit = 15}) async {
    // ① 优先 QQ 官方免登录搜索（实测稳定秒回，不依赖第三方搜索节点）。
    try {
      final rnd = Random();
      final guid = '${1000000000 + rnd.nextInt(999999999)}${rnd.nextInt(10)}';
      final plain = jsonEncode({
        'comm': {
          'ct': 19,
          'cv': 1859,
          'format': 'json',
          'uin': '0',
          'platform': 'yqq.json',
          'needNewCode': 0,
          'guid': guid,
        },
        'req_1': {
          'module': 'music.search.SearchCgiService',
          'method': 'DoSearchForQQMusicDesktop',
          'param': {
            'query': keyword,
            'num_per_page': limit.clamp(1, 50),
            'page_num': 1,
            'search_type': 0,
          },
        },
      });
      final sign = qqMusicZzcSign(plain);
      final uri = Uri.https('u6.y.qq.com', '/cgi-bin/musics.fcg', {
        'sign': sign,
        '_': '${DateTime.now().millisecondsSinceEpoch}',
      });
      final resp = await _post(
        uri,
        {
          'User-Agent': _desktopUa,
          'Referer': 'https://y.qq.com/',
          'Origin': 'https://y.qq.com',
          'Content-Type': 'application/json; charset=utf-8',
        },
        plain,
      );
      if (resp.statusCode == 200) {
        final hit = parseQqOfficialSearch(resp.body);
        if (hit.isNotEmpty) return hit;
      }
    } on Object {
      // 回退落月 V2。
    }
    return searchQqVkeys(keyword, limit: limit);
  }

  static List<AggregatorTrack> parseQqOfficialSearch(String body) {
    final root = _tryJsonMap(body);
    final req1 = root?['req_1'];
    if (req1 is! Map || _intOf(req1['code']) != 0) return const [];
    final list = (((req1['data'] as Map?)?['body'] as Map?)?['song']
            as Map?)?['list'] as List? ??
        const [];
    final out = <AggregatorTrack>[];
    for (final raw in list) {
      if (raw is! Map) continue;
      final mid = (raw['mid'] ?? '').toString().trim();
      if (mid.isEmpty) continue;
      final file = raw['file'] is Map ? raw['file'] as Map : const {};
      final singers = (raw['singer'] as List? ?? const [])
          .whereType<Map>()
          .map((s) => (s['name'] ?? '').toString().trim())
          .where((n) => n.isNotEmpty)
          .join(' / ');
      final album = raw['album'] is Map ? raw['album'] as Map : const {};
      final albumMid = (album['mid'] ?? '').toString().trim();
      final flacSize = _intOf(file['size_flac']);
      final mp3Size = _intOf(file['size_320mp3']);
      final m4aSize = _intOf(file['size_128mp3']);
      out.add(AggregatorTrack(
        source: AggregatorSource.qq,
        id: mid,
        title: (raw['title'] ?? raw['name'] ?? '').toString().trim(),
        artist: singers,
        album: (album['title'] ?? album['name'] ?? '').toString().trim(),
        durationSec: _intOf(raw['interval']),
        ext: flacSize > 0
            ? 'flac'
            : mp3Size > 0
                ? 'mp3'
                : m4aSize > 0
                    ? 'm4a'
                    : '',
        sizeBytes: flacSize > 0
            ? flacSize
            : mp3Size > 0
                ? mp3Size
                : m4aSize,
        coverUrl: albumMid.isEmpty
            ? ''
            : 'https://y.gtimg.cn/music/photo_new/T002R300x300M000$albumMid.jpg',
      ));
    }
    return out;
  }

  // —— 2b. 网易云（免登录：官方搜索 + dm.jfjt.cc 无损解析） ——

  Future<List<AggregatorTrack>> searchNetease(String keyword,
      {int limit = 15}) async {
    final uri = Uri.https('music.163.com', '/api/search/get/web');
    final body = _formEncode({
      's': keyword,
      'type': '1',
      'offset': '0',
      'limit': '$limit',
    });
    final resp = await _post(
      uri,
      {
        'User-Agent': _desktopUa,
        'Referer': 'https://music.163.com/',
        'Content-Type': 'application/x-www-form-urlencoded',
      },
      body,
    );
    if (resp.statusCode != 200) return const [];
    return parseNeteaseSearch(resp.body);
  }

  static List<AggregatorTrack> parseNeteaseSearch(String body) {
    final root = _tryJsonMap(body);
    if (root == null || _intOf(root['code']) != 200) return const [];
    final songs = (root['result'] as Map?)?['songs'];
    if (songs is! List) return const [];
    final out = <AggregatorTrack>[];
    for (final raw in songs) {
      if (raw is! Map) continue;
      final id = (raw['id'] ?? '').toString().trim();
      if (id.isEmpty || id == '0') continue;
      final artistsRaw = raw['artists'] ?? raw['ar'];
      final artist = artistsRaw is List
          ? artistsRaw
              .whereType<Map>()
              .map((a) => (a['name'] ?? '').toString().trim())
              .where((s) => s.isNotEmpty)
              .join(' / ')
          : '';
      final albumRaw = raw['album'] ?? raw['al'];
      final album =
          albumRaw is Map ? (albumRaw['name'] ?? '').toString().trim() : '';
      final durMs = _intOf(raw['duration'] ?? raw['dt']);
      out.add(AggregatorTrack(
        source: AggregatorSource.netease,
        id: id,
        title: (raw['name'] ?? '').toString().trim(),
        artist: artist,
        album: album,
        durationSec: durMs > 0 ? durMs ~/ 1000 : 0,
      ));
    }
    return out;
  }

  Future<AggregatorResolved?> resolveNeteaseUrl(String songId) async {
    final jf = await _resolveNeteaseJfjt(songId);
    if (jf != null) return jf;
    return _resolveNeteaseHaitangw(songId);
  }

  // —— 2c. 酷狗（严格照搬 LenoMusic kugou_core.leno：移动端搜三档 → Web 补 Res 母带与封面 → trackercdn → baka/HYW 兜底） ——

  /// 酷狗 CDN 鉴权 key：`md5(hash + "kgcloudv2")`，hash 大小写敏感、原样参与计算。
  static String kugouCdnKey(String hash) =>
      md5.convert(utf8.encode('${hash}kgcloudv2')).toString();

  static bool _kugouTierOk(
    Map s,
    String hashKey,
    String sizeKey,
    String payKey,
    String priceKey,
    String privKey,
  ) {
    final h = (s[hashKey] ?? '').toString().trim();
    if (h.isEmpty) return false;
    if (_intOf(s[sizeKey]) <= 0) return false;
    if (_intOf(s[payKey]) != 0) return false;
    if (_intOf(s[priceKey]) != 0) return false;
    if (_intOf(s[privKey]) != 0) return false;
    return true;
  }

  Future<List<AggregatorTrack>> searchKugou(String keyword,
      {int limit = 15}) async {
    final query = {
      'format': 'json',
      'keyword': keyword,
      'page': '1',
      'pagesize': '$limit',
      'showtype': '1',
    };
    ({int statusCode, String body})? resp;
    try {
      resp = await _get(
        Uri.https('mobilecdn.kugou.com', '/api/v3/search/song', query),
        {'User-Agent': _desktopUa},
      );
    } on Object {
      // 某些网络环境 mobilecdn TLS 校验失败，退回 http。
      resp = await _get(
        Uri.http('mobilecdn.kugou.com', '/api/v3/search/song', query),
        {'User-Agent': _desktopUa},
      );
    }
    if (resp.statusCode != 200) return const [];
    final rows = parseKugouSearch(resp.body);
    if (rows.isEmpty) return rows;

    // Web 搜索补 Res 母带档与封面（失败不影响主结果）。
    try {
      final webResp = await _get(
        Uri.https('songsearch.kugou.com', '/song_search_v2', {
          'format': 'json',
          'keyword': keyword,
          'platform': 'WebFilter',
          'page': '1',
          'pagesize': '$limit',
        }),
        {'User-Agent': _desktopUa},
      ).timeout(const Duration(seconds: 3));
      if (webResp.statusCode == 200) {
        return mergeKugouWebMeta(rows, webResp.body);
      }
    } on Object {
      // 忽略补强失败。
    }
    return rows;
  }

  static List<AggregatorTrack> parseKugouSearch(String body) {
    final root = _tryJsonMap(body);
    final info = (root?['data'] as Map?)?['info'];
    if (info is! List) return const [];
    final out = <AggregatorTrack>[];
    for (final raw in info) {
      if (raw is! Map) continue;
      final h128 = (raw['hash'] ?? '').toString().trim();
      if (h128.isEmpty) continue;
      String id = h128;
      String ext = '';
      int sizeBytes = 0;
      if (_kugouTierOk(raw, 'sqhash', 'sqfilesize', 'pay_type_sq', 'price_sq',
          'sqprivilege')) {
        id = (raw['sqhash'] ?? '').toString().trim();
        ext = 'flac';
        sizeBytes = _intOf(raw['sqfilesize']);
      } else if (_kugouTierOk(raw, '320hash', '320filesize', 'pay_type_320',
          'price_320', '320privilege')) {
        id = (raw['320hash'] ?? '').toString().trim();
        ext = 'mp3';
        sizeBytes = _intOf(raw['320filesize']);
      } else if (_kugouTierOk(
          raw, 'hash', 'filesize', 'pay_type', 'price', 'privilege')) {
        id = h128;
        ext = 'mp3';
        sizeBytes = _intOf(raw['filesize']);
      }
      out.add(AggregatorTrack(
        source: AggregatorSource.kugou,
        id: id,
        title: (raw['songname'] ?? '').toString().trim(),
        artist: (raw['singername'] ?? '').toString().trim(),
        album: (raw['album_name'] ?? '').toString().trim(),
        durationSec: _intOf(raw['duration']),
        ext: ext,
        sizeBytes: sizeBytes,
      ));
    }
    return out;
  }

  /// 用 Web 搜索结果按三档/Res hash 补齐 Res 母带档与封面（仅升级已判免费可下的行）。
  static List<AggregatorTrack> mergeKugouWebMeta(
    List<AggregatorTrack> rows,
    String webBody,
  ) {
    final root = _tryJsonMap(webBody);
    final lists = (root?['data'] as Map?)?['lists'];
    if (lists is! List) return rows;

    final resMap = <String, ({String hash, int size})>{};
    final imgMap = <String, String>{};
    for (final raw in lists) {
      if (raw is! Map) continue;
      final keys = <String>[
        (raw['FileHash'] ?? '').toString().trim().toUpperCase(),
        (raw['HQFileHash'] ?? '').toString().trim().toUpperCase(),
        (raw['SQFileHash'] ?? '').toString().trim().toUpperCase(),
        (raw['ResFileHash'] ?? '').toString().trim().toUpperCase(),
      ].where((k) => k.isNotEmpty).toList();

      final resHash =
          (raw['ResFileHash'] ?? '').toString().trim().toUpperCase();
      final resSize = _intOf(raw['ResFileSize']);
      if (resHash.isNotEmpty && resSize > 0) {
        for (final k in keys) {
          resMap[k] = (hash: resHash, size: resSize);
        }
      }

      var img = (raw['Image'] ?? '').toString().trim();
      if (img.isEmpty) img = (raw['AlbumImage'] ?? '').toString().trim();
      if (img.contains('imge.kugou.com/stdmusic')) {
        img = img.replaceAll('{size}', '480');
        for (final k in keys) {
          imgMap[k] = img;
        }
      }
    }

    return [
      for (final row in rows)
        () {
          final key = row.id.toUpperCase();
          final res =
              (row.ext.isNotEmpty && row.sizeBytes > 0) ? resMap[key] : null;
          final upgrade = res != null && res.size > row.sizeBytes;
          final cover = imgMap[key] ?? row.coverUrl;
          if (!upgrade && cover == row.coverUrl) return row;
          return AggregatorTrack(
            source: row.source,
            id: upgrade ? res.hash : row.id,
            title: row.title,
            artist: row.artist,
            album: row.album,
            durationSec: row.durationSec,
            ext: upgrade ? 'flac' : row.ext,
            sizeBytes: upgrade ? res.size : row.sizeBytes,
            coverUrl: cover,
            directUrl: upgrade ? '' : row.directUrl,
            extra: row.extra,
          );
        }(),
    ];
  }

  Future<AggregatorResolved?> resolveKugouUrl(String hash) async {
    if (hash.trim().isEmpty) return null;
    // ① 酷狗官方免签名 CDN（免费曲/翻唱可直接拿 FLAC / Res）；首次偶发抖动自动重试一次。
    final cdnHit = await _tryWithRetry<AggregatorResolved>(() async {
      final uri = Uri.https('trackercdn.kugou.com', '/i/v2/', {
        'cdnBackup': '1',
        'behavior': 'download',
        'pid': '1',
        'cmd': '21',
        'appid': '1001',
        'hash': hash,
        'key': kugouCdnKey(hash),
      });
      final resp = await _get(uri, {'User-Agent': _desktopUa});
      if (resp.statusCode != 200) return null;
      return parseKugouCdn(resp.body);
    });
    if (cdnHit != null) return cdnHit;

    // ② 第三方兜底：HYW 聚合（LenoMusic thirdparty.leno 公开共享卡密）。
    return _tryWithRetry<AggregatorResolved>(
      () async {
        final uri = Uri.http('103.79.184.97', '/api/music/url', {
          'source': 'kg',
          'songId': hash,
          'quality': 'flac',
          'key': '6C1F-53W0-GRKI-EVFG',
        });
        final resp = await _get(uri, {'User-Agent': _desktopUa});
        if (resp.statusCode != 200) return null;
        final root = _tryJsonMap(resp.body);
        if (_intOf(root?['code']) != 200) return null;
        final data = root?['data'];
        final url = data is Map ? (data['url'] ?? '').toString().trim() : '';
        if (!url.startsWith('http')) return null;
        final ext = extFromUrl(url);
        return AggregatorResolved(
          url: url,
          ext: ext.isEmpty ? 'mp3' : ext,
          sizeBytes:
              data is Map ? parseSizeBytes((data['size'] ?? '').toString()) : 0,
          via: 'hyw',
        );
      },
      timeout: _fallbackTimeout,
      attempts: 1,
    );
  }

  static AggregatorResolved? parseKugouCdn(String body) {
    final root = _tryJsonMap(body);
    if (root == null || _intOf(root['status']) != 1) return null;
    final urls = root['mp3Url'];
    if (urls is! List) return null;
    for (final raw in urls) {
      final url = raw?.toString().trim() ?? '';
      if (url.startsWith('http')) {
        final ext = extFromUrl(url);
        return AggregatorResolved(
          url: url,
          ext: ext.isEmpty ? 'mp3' : ext,
          via: 'kugou-cdn',
        );
      }
    }
    return null;
  }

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
    // ① 优先免登录 FLAC 直链聚合（LenoMusic 实测）；首次冷连接偶发超时自动重试一次。
    final directHit = await _tryWithRetry<AggregatorResolved>(() async {
      final uri = Uri.http('music.xn--q35am7h.site', '/', {
        'api': 'get_song_with_source',
        'id': track.id,
        'source': 'QQ音乐',
      });
      final resp = await _get(uri, {'User-Agent': _desktopUa});
      if (resp.statusCode != 200) return null;
      return parseQqDirect(resp.body);
    });
    if (directHit != null) return directHit;
    // ② 落月 V2 点歌模式兜底（拒绝 30s 音乐试听）
    final word = '${track.title} ${track.artist}'.trim();
    for (final q in const [10, 9, 8]) {
      try {
        final uri = Uri.https('api.vkeys.cn', '/v2/music/tencent', {
          'word': word,
          'choose': '1',
          'quality': '$q',
        });
        final resp = await _get(uri, {'User-Agent': _desktopUa})
            .timeout(_fallbackTimeout);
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

  Future<AggregatorResolved?> _resolveNeteaseJfjt(String songId) =>
      _tryWithRetry<AggregatorResolved>(() async {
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
      });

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

  Future<AggregatorResolved?> _resolveNeteaseHaitangw(String songId) =>
      _tryWithRetry<AggregatorResolved>(
        () async {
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
        },
        timeout: _fallbackTimeout,
        attempts: 1,
      );

  // —— 6. YouTube Music（免登录 InnerTube API，经全局代理访问） ——

  Future<List<AggregatorTrack>> searchYoutube(String keyword,
      {int limit = 15}) async {
    final uri = Uri.parse(
        'https://music.youtube.com/youtubei/v1/search?prettyPrint=false');
    final resp = await _proxyPost(
      uri,
      const {
        'Content-Type': 'application/json',
        'Origin': 'https://music.youtube.com',
        'Referer': 'https://music.youtube.com/',
      },
      jsonEncode({
        'context': {
          'client': {
            'clientName': 'WEB_REMIX',
            'clientVersion': '1.20240501.01.00',
            'hl': 'zh-CN',
            'gl': 'US',
          },
        },
        'query': keyword,
        // 仅搜歌曲（Songs）。
        'params': 'EgWKAQIIAWoKEAMQBBAJEAoQBQ%3D%3D',
      }),
    );
    if (resp.statusCode != 200) return const [];
    final decoded = jsonDecode(resp.body);
    final items = <AggregatorTrack>[];
    final seen = <String>{};

    void walk(dynamic node) {
      if (items.length >= limit) return;
      if (node is Map<String, dynamic>) {
        final r = node['musicResponsiveListItemRenderer'];
        if (r is Map<String, dynamic>) {
          final track = _parseYoutubeItem(r);
          if (track != null && seen.add(track.id)) items.add(track);
          return;
        }
        for (final v in node.values) {
          walk(v);
        }
      } else if (node is List) {
        for (final e in node) {
          walk(e);
        }
      }
    }

    walk(decoded);
    return items;
  }

  AggregatorTrack? _parseYoutubeItem(Map<String, dynamic> r) {
    String? videoId;
    final pItem = r['playlistItemData'];
    if (pItem is Map<String, dynamic> && pItem['videoId'] is String) {
      videoId = pItem['videoId'] as String;
    }
    videoId ??= ((((r['overlay'] as Map?)?['musicItemThumbnailOverlayRenderer']
                as Map?)?['content'] as Map?)?['musicPlayButtonRenderer']
            as Map?)?['playNavigationEndpoint']?['watchEndpoint']?['videoId']
        as String?;
    if (videoId == null || videoId.isEmpty) return null;

    final flex = (r['flexColumns'] as List?) ?? const [];
    String readColText(int idx) {
      if (idx >= flex.length) return '';
      final col = flex[idx];
      final runs =
          ((((col as Map?)?['musicResponsiveListItemFlexColumnRenderer']
                  as Map?)?['text'] as Map?)?['runs'] as List?) ??
              const [];
      return runs
          .map((e) =>
              (e is Map && e['text'] is String) ? e['text'] as String : '')
          .join()
          .trim();
    }

    final title = readColText(0);
    if (title.isEmpty) return null;
    final metaLine = readColText(1);
    final parts = metaLine
        .split('•')
        .map((s) => s.trim())
        .where((s) => s.isNotEmpty)
        .toList();
    var artist = '';
    var album = '';
    var durationSec = 0;
    for (var i = 0; i < parts.length; i++) {
      final p = parts[i];
      if (RegExp(r'^\d{1,2}:\d{2}(?::\d{2})?$').hasMatch(p)) {
        durationSec = _parseDurationText(p);
      } else if (artist.isEmpty) {
        artist = p;
      } else if (album.isEmpty) {
        album = p;
      }
    }

    final thumbs = (((r['thumbnail'] as Map?)?['musicThumbnailRenderer']
        as Map?)?['thumbnail'] as Map?)?['thumbnails'] as List?;
    final cover = (thumbs != null && thumbs.isNotEmpty && thumbs.last is Map)
        ? (thumbs.last['url'] as String? ?? '')
        : '';

    return AggregatorTrack(
      source: AggregatorSource.youtube,
      id: videoId,
      title: title,
      artist: artist,
      album: album,
      durationSec: durationSec,
      ext: 'm4a',
      coverUrl: cover,
    );
  }

  static int _parseDurationText(String text) {
    final segs = text.split(':').map((e) => int.tryParse(e) ?? 0).toList();
    if (segs.length == 2) return segs[0] * 60 + segs[1];
    if (segs.length == 3) return segs[0] * 3600 + segs[1] * 60 + segs[2];
    return 0;
  }

  /// 通过 InnerTube `/player` 解析直链音频（优先 ANDROID / IOS 的 `audio/mp4` m4a，
  /// 兼容 Windows / Android / iOS 播放与下载）。
  ///
  /// 补齐与客户端上下文匹配的 `User-Agent` / `X-YouTube-Client-*` 头，并在
  /// `www.youtube.com` 失败或被拦时回退到 `music.youtube.com`；全部失败时抛出包含
  /// 真实原因（如 `LOGIN_REQUIRED`、HTTP 状态码、超时）的 [AggregatorException]。
  Future<AggregatorResolved?> resolveYoutubeUrl(String videoId) async {
    const profiles = <({
      Map<String, Object?> client,
      Map<String, String> headers,
    })>[
      (
        client: {
          'clientName': 'ANDROID',
          'clientVersion': '20.10.38',
          'androidSdkVersion': 30,
          'osName': 'Android',
          'osVersion': '11',
          'hl': 'en',
          'gl': 'US',
        },
        headers: {
          'Content-Type': 'application/json',
          'User-Agent':
              'com.google.android.youtube/20.10.38 (Linux; U; Android 11) gzip',
          'X-YouTube-Client-Name': '3',
          'X-YouTube-Client-Version': '20.10.38',
        },
      ),
      (
        client: {
          'clientName': 'IOS',
          'clientVersion': '20.10.4',
          'deviceMake': 'Apple',
          'deviceModel': 'iPhone16,2',
          'osName': 'iPhone',
          'osVersion': '18.3.2.22D82',
          'hl': 'en',
          'gl': 'US',
        },
        headers: {
          'Content-Type': 'application/json',
          'User-Agent':
              'com.google.ios.youtube/20.10.4 (iPhone16,2; U; CPU iOS 18_3_2 like Mac OS X;)',
          'X-YouTube-Client-Name': '5',
          'X-YouTube-Client-Version': '20.10.4',
        },
      ),
    ];
    final endpoints = <Uri>[
      Uri.parse('https://www.youtube.com/youtubei/v1/player?prettyPrint=false'),
      Uri.parse(
          'https://music.youtube.com/youtubei/v1/player?prettyPrint=false'),
    ];
    String? lastReason;
    for (final uri in endpoints) {
      for (final profile in profiles) {
        final clientName = profile.client['clientName'];
        try {
          final resp = await _proxyPost(
            uri,
            profile.headers,
            jsonEncode({
              'context': {'client': profile.client},
              'videoId': videoId,
              'contentCheckOk': true,
              'racyCheckOk': true,
            }),
          ).timeout(const Duration(seconds: 10));
          if (resp.statusCode != 200) {
            lastReason = '${uri.host}/$clientName HTTP ${resp.statusCode}';
            continue;
          }
          final data = jsonDecode(resp.body) as Map<String, dynamic>;
          final ps = data['playabilityStatus'] as Map?;
          final status = ps?['status'];
          if (status != 'OK') {
            final reason = (ps?['reason'] as String? ?? '').trim();
            lastReason = reason.isNotEmpty
                ? '$status: $reason'
                : '$status (${uri.host}/$clientName)';
            continue;
          }
          final streaming = data['streamingData'] as Map?;
          final adaptive = (streaming?['adaptiveFormats'] as List?) ?? const [];
          final progressive = (streaming?['formats'] as List?) ?? const [];
          final chosen = _pickBestYoutubeAudio(adaptive) ??
              _pickBestYoutubeAudio(progressive);
          if (chosen != null) {
            final mime = chosen['mimeType'] as String? ?? '';
            final ext = mime.startsWith('audio/webm') ? 'webm' : 'm4a';
            final size = int.tryParse('${chosen['contentLength'] ?? ''}') ?? 0;
            return AggregatorResolved(
              url: chosen['url'] as String,
              ext: ext,
              sizeBytes: size,
              via: 'youtube',
            );
          }
          lastReason = 'no playable audio url (${uri.host}/$clientName)';
        } on Object catch (e) {
          lastReason = '${uri.host}/$clientName: $e';
        }
      }
    }
    if (lastReason != null && lastReason.isNotEmpty) {
      throw AggregatorException(
        yxTr('YouTube 解析失败：{reason}', {'reason': lastReason}),
      );
    }
    return null;
  }

  static Map<String, dynamic>? _pickBestYoutubeAudio(List<dynamic> formats) {
    Map<String, dynamic>? bestMp4;
    int bestMp4Rate = -1;
    Map<String, dynamic>? bestAny;
    int bestAnyRate = -1;
    for (final item in formats) {
      if (item is! Map<String, dynamic>) continue;
      final mime = item['mimeType'] as String? ?? '';
      final url = item['url'] as String? ?? '';
      if ((!mime.startsWith('audio/') && !mime.startsWith('video/mp4')) ||
          !url.startsWith('https://')) {
        continue;
      }
      final bitrate = (item['bitrate'] as num?)?.toInt() ?? 0;
      if (mime.startsWith('audio/mp4') && bitrate > bestMp4Rate) {
        bestMp4 = item;
        bestMp4Rate = bitrate;
      }
      if (mime.startsWith('audio/') && bitrate > bestAnyRate) {
        bestAny = item;
        bestAnyRate = bitrate;
      } else if (bestAny == null && mime.startsWith('video/mp4')) {
        bestAny = item;
        bestAnyRate = bitrate;
      }
    }
    return bestMp4 ?? bestAny;
  }

  // —— 7. Bilibili（免登录纯音频 DASH m4a，国内直连） ——

  static const _biliHeaders = <String, String>{
    'User-Agent': _desktopUa,
    'Referer': 'https://www.bilibili.com/',
    'Cookie': 'buvid3=11111111-2222-3333-4444-555555555555infoc',
  };

  Future<List<AggregatorTrack>> searchBilibili(String keyword,
      {int limit = 15}) async {
    final uri = Uri.https('api.bilibili.com', '/x/web-interface/search/type', {
      'search_type': 'video',
      'keyword': keyword,
      'page': '1',
      'page_size': '$limit',
    });
    final resp = await _get(uri, _biliHeaders);
    if (resp.statusCode != 200) return const [];
    final data = jsonDecode(resp.body);
    if (data is! Map<String, dynamic> || data['code'] != 0) return const [];
    final results = ((data['data'] as Map?)?['result'] as List?) ?? const [];
    final out = <AggregatorTrack>[];
    for (final item in results) {
      if (item is! Map<String, dynamic>) continue;
      final bvid = (item['bvid'] as String? ?? '').trim();
      if (bvid.isEmpty) continue;
      final rawTitle = (item['title'] as String? ?? '').trim();
      final title = rawTitle
          .replaceAll(RegExp(r'<[^>]+>'), '')
          .replaceAll('&amp;', '&')
          .replaceAll('&quot;', '"')
          .replaceAll('&#39;', "'")
          .replaceAll('&lt;', '<')
          .replaceAll('&gt;', '>')
          .trim();
      if (title.isEmpty) continue;
      final author = (item['author'] as String? ?? '').trim();
      final durText = (item['duration'] as String? ?? '').trim();
      var pic = (item['pic'] as String? ?? '').trim();
      if (pic.startsWith('//')) pic = 'https:$pic';
      out.add(AggregatorTrack(
        source: AggregatorSource.bilibili,
        id: bvid,
        title: title,
        artist: author,
        durationSec: _parseDurationText(durText),
        ext: 'm4a',
        coverUrl: pic,
      ));
      if (out.length >= limit) break;
    }
    return out;
  }

  Future<AggregatorResolved?> resolveBilibiliUrl(String bvid) async {
    final viewUri =
        Uri.https('api.bilibili.com', '/x/web-interface/view', {'bvid': bvid});
    final viewResp = await _tryWithRetry(
      () => _get(viewUri, _biliHeaders),
      timeout: _resolveTimeout,
    );
    if (viewResp == null || viewResp.statusCode != 200) return null;
    final viewData = jsonDecode(viewResp.body);
    if (viewData is! Map<String, dynamic> || viewData['code'] != 0) return null;
    final cid = (viewData['data'] as Map?)?['cid'];
    if (cid == null) return null;

    final playUri = Uri.https('api.bilibili.com', '/x/player/playurl', {
      'bvid': bvid,
      'cid': '$cid',
      'fnval': '16',
      'fourk': '0',
    });
    final playResp = await _tryWithRetry(
      () => _get(playUri, {
        'User-Agent': _desktopUa,
        'Referer': 'https://www.bilibili.com/video/$bvid',
      }),
      timeout: _resolveTimeout,
    );
    if (playResp == null || playResp.statusCode != 200) return null;
    final playData = jsonDecode(playResp.body);
    if (playData is! Map<String, dynamic> || playData['code'] != 0) return null;
    final audios =
        (((playData['data'] as Map?)?['dash'] as Map?)?['audio'] as List?) ??
            const [];
    Map<String, dynamic>? best;
    var bestRate = -1;
    for (final a in audios) {
      if (a is! Map<String, dynamic>) continue;
      final url = (a['baseUrl'] as String?) ?? (a['base_url'] as String?) ?? '';
      if (!url.startsWith('http')) continue;
      final bw = (a['bandwidth'] as num?)?.toInt() ?? 0;
      if (bw > bestRate) {
        best = a;
        bestRate = bw;
      }
    }
    if (best == null) return null;
    final url =
        (best['baseUrl'] as String?) ?? (best['base_url'] as String?) ?? '';
    return AggregatorResolved(
      url: url,
      ext: 'm4a',
      via: 'bilibili',
    );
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
      AggregatorSource.qq => await resolveQqUrl(track),
      AggregatorSource.netease => await resolveNeteaseUrl(track.id),
      AggregatorSource.kugou => await resolveKugouUrl(track.id),
      AggregatorSource.kuwo => await resolveKuwoUrl(track.id),
      AggregatorSource.yinyueku => await resolveYinyuekuUrl(track),
      AggregatorSource.bilibili => await resolveBilibiliUrl(track.id),
      AggregatorSource.youtube => await resolveYoutubeUrl(track.id),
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
