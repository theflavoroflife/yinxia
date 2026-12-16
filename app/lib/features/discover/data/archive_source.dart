// Internet Archive（archive.org）曲源，P1 多源聚合的第二个源（FR-2.4）。
//
// 和 Jamendo 最大的不同：IA 的搜索（advancedsearch）只到 **item** 级——一个
// item 是一张专辑/一场演出/一个单曲上传，逐首曲目要再调一次
// `/metadata/<identifier>`。搜索结果因此收成 [SourceTrack.isCollection] 的
// 「专辑行」，用户点开才拉逐首（[tracksOf]）：要是搜一页就并发拉 20 个
// metadata，在 ≤1 req/s 的闸门下得等 20 秒。
//
// 合规：
//  · 只搜带 creativecommons.org 许可链接的 item（查询里带
//    `licenseurl:*creativecommons.org*`）——IA 上大量音频没有明确授权
//    （比如 etree 的现场录音），不碰；许可必须展示（FR-2.2）对 IA 同样成立；
//  · 不需要 key；UA 照 Jamendo 带上 Yinxia/<ver>；限速由外面包的
//    ThrottledSourceHttpClient 管（providers 给 IA 单独一道闸，见那边的注）。
//
// 字段映射（2026-11-30 对真接口抓过）：
//   搜索 `response.numFound` / `response.docs[]{identifier,title,creator,
//   licenseurl}`，creator 可能是字符串也可能是数组；
//   metadata `metadata{title,creator,licenseurl}` + `files[]{name,source,
//   format,original,title,track,length,album,artist,creator}`，length 有
//   "92.02"（秒）和 "01:32" 两种写法。
library;

import 'dart:convert';

import 'package:yinxia/l10n/yx_l10n.dart';

import '../../../core/models/json.dart';
import 'music_source.dart';
import 'source_http.dart';

class InternetArchiveSource implements MusicSource {
  InternetArchiveSource({
    required SourceHttpClient http,
    required String appVersion,
    this.searchCacheTtl = const Duration(hours: 24),
    this.browseCacheTtl = const Duration(minutes: 2),
    this.itemCacheTtl = const Duration(hours: 24),
    int Function()? nowMs,
  })  : _http = http,
        _nowMs = nowMs ?? (() => DateTime.now().millisecondsSinceEpoch),
        _userAgent = 'Yinxia/$appVersion';

  /// TTL 的取舍同 JamendoSource（搜索 24h、浏览 2 分钟）；item 的文件
  /// 清单几乎不变，24h。
  final Duration searchCacheTtl;
  final Duration browseCacheTtl;
  final Duration itemCacheTtl;

  static const _host = 'archive.org';

  final SourceHttpClient _http;
  final String _userAgent;
  final int Function() _nowMs;

  final _pageCache = <String, _Cached<SearchPage>>{};
  final _itemCache = <String, _Cached<List<SourceTrack>>>{};

  @override
  String get id => 'archive';

  @override
  String get displayName => 'Internet Archive';

  @override
  Future<SearchPage> search(String query,
      {int offset = 0, int limit = 20}) async {
    final keyword = query.trim();
    if (keyword.isEmpty) {
      return SearchPage(items: const [], offset: offset, limit: limit);
    }
    return _page(
      key: 'search|${keyword.toLowerCase()}|$offset|$limit',
      ttl: searchCacheTtl,
      // 用户的词整个包进括号：里面若有 OR / AND 之类，别让它和后面的
      // 限定条件拼出意外的优先级。引号去掉——落单的引号会让整条查询 400。
      q: '(${keyword.replaceAll('"', ' ')})',
      sortByDownloads: false,
      offset: offset,
      limit: limit,
    );
  }

  @override
  Future<List<SourceTrack>> browse({String? tag}) async {
    final page = await _page(
      key: 'browse|${tag ?? ''}',
      ttl: browseCacheTtl,
      // 「推荐」= 下载量最高的 CC 音频；风格 = subject 字段。IA 的
      // subject 是上传者随手填的，hiphop 多半写成 "hip hop"，两种都认。
      q: tag == null || tag.isEmpty
          ? null
          : tag == 'hiphop'
              ? 'subject:(hiphop OR "hip hop")'
              : 'subject:($tag)',
      sortByDownloads: true,
      offset: 0,
      limit: 20,
    );
    return page.items;
  }

  @override
  Future<Uri> resolveStream(SourceTrack track) async {
    if (track.streamUrl.isEmpty) {
      throw SourceException(SourceException.badResponse, yxTr('这条结果没有试听地址'));
    }
    return Uri.parse(track.streamUrl);
  }

  @override
  Future<DownloadSpec> resolveDownload(
      SourceTrack track, QualityTier tier) async {
    final pick = pickDownloadOption(track.downloadOptions, tier);
    if (pick == null) {
      throw SourceException(
          SourceException.notDownloadable, yxTr('该曲目不提供下载，仅可试听'));
    }
    return pick;
  }

  @override
  Future<List<SourceTrack>> tracksOf(SourceTrack track) async {
    if (!track.isCollection) return [track];
    final identifier = track.remoteId;
    final cached = _itemCache[identifier];
    if (cached != null && cached.expiresMs > _nowMs()) return cached.value;
    final decoded = await _getJson(Uri.https(_host, '/metadata/$identifier'));
    final tracks = _parseItem(identifier, decoded, fallback: track);
    _itemCache[identifier] =
        _Cached(tracks, _nowMs() + itemCacheTtl.inMilliseconds);
    return tracks;
  }

  // ---- 搜索 ----

  Future<SearchPage> _page({
    required String key,
    required Duration ttl,
    required String? q,
    required bool sortByDownloads,
    required int offset,
    required int limit,
  }) async {
    final cached = _pageCache[key];
    if (cached != null && cached.expiresMs > _nowMs()) return cached.value;
    // advancedsearch 只有 page（1 起）没有 start：offset 不是 limit 的整
    // 倍数时向下取整——聚合层永远按整页取，碰不到这种情况。
    final page = offset ~/ (limit < 1 ? 1 : limit) + 1;
    final uri = Uri.https(_host, '/advancedsearch.php', {
      'q': [
        if (q != null) q,
        'mediatype:(audio)',
        'licenseurl:*creativecommons.org*',
      ].join(' AND '),
      'fl[]': ['identifier', 'title', 'creator', 'licenseurl'],
      if (sortByDownloads) 'sort[]': 'downloads desc',
      'rows': '$limit',
      'page': '$page',
      'output': 'json',
    });
    final decoded = await _getJson(uri);
    final response = decoded['response'];
    if (response is! Map<String, dynamic> || response['docs'] is! List) {
      throw SourceException(
          SourceException.badResponse, yxTr('Internet Archive 响应里没有 docs 数组'));
    }
    final result = SearchPage(
      items: [
        for (final doc in response['docs'] as List)
          if (doc is Map<String, dynamic> &&
              asString(doc['identifier']).isNotEmpty)
            _parseDoc(doc),
      ],
      offset: offset,
      limit: limit,
      totalCount: asIntOrNull(response['numFound']),
    );
    _pageCache[key] = _Cached(result, _nowMs() + ttl.inMilliseconds);
    return result;
  }

  SourceTrack _parseDoc(Map<String, dynamic> doc) {
    final identifier = asString(doc['identifier']);
    return SourceTrack(
      sourceId: id,
      remoteId: identifier,
      title: _text(doc['title']).isEmpty ? identifier : _text(doc['title']),
      artist: _text(doc['creator']),
      album: '',
      durationMs: 0,
      streamUrl: '',
      coverUrl: _coverUrl(identifier),
      license: _licenseOf(doc['licenseurl']),
      pageUrl: 'https://archive.org/details/$identifier',
      isCollection: true,
    );
  }

  // ---- item → 逐首 ----

  /// 把 files[] 收成曲目：每个 **original** 音频文件是一首；它的
  /// derivative（IA 自动转出来的 VBR MP3 / 64k MP3 / Ogg）是同一首的其他
  /// 档位，按 `original` 字段挂回去。
  List<SourceTrack> _parseItem(String identifier, Map<String, dynamic> decoded,
      {required SourceTrack fallback}) {
    final files = decoded['files'];
    if (files is! List) {
      // 不存在的 identifier IA 回 `{}`（HTTP 200）。
      throw SourceException(
          SourceException.badResponse, yxTr('Internet Archive 的 item 没有文件清单'));
    }
    final meta = decoded['metadata'] is Map<String, dynamic>
        ? decoded['metadata'] as Map<String, dynamic>
        : const <String, dynamic>{};
    final itemTitle =
        _text(meta['title']).isEmpty ? fallback.title : _text(meta['title']);
    final itemCreator = _text(meta['creator']).isEmpty
        ? fallback.artist
        : _text(meta['creator']);
    final license = _licenseOf(meta['licenseurl']) ?? fallback.license;

    final originals = <Map<String, dynamic>>[];
    final derivatives = <String, List<Map<String, dynamic>>>{};
    for (final f in files) {
      if (f is! Map<String, dynamic>) continue;
      final name = asString(f['name']);
      if (_audioExt(name) == null) continue;
      if (asString(f['source']) == 'original') {
        originals.add(f);
      } else {
        final of = asString(f['original']);
        if (of.isNotEmpty) (derivatives[of] ??= []).add(f);
      }
    }

    final tracks = <(int, String, SourceTrack)>[];
    for (final f in originals) {
      final name = asString(f['name']);
      final variants = [f, ...?derivatives[name]];
      final options = [
        for (final v in variants)
          DownloadSpec(
            url: _fileUrl(identifier, asString(v['name'])),
            format: _audioExt(asString(v['name']))!,
            quality: _qualityLabel(v),
          ),
      ]..sort((a, b) => _rank(b).compareTo(_rank(a)));
      // 试听：最好的有损档（流量友好、mpv 都能放）；全是无损就放原件。
      final stream =
          options.firstWhere((o) => !o.isLossless, orElse: () => options.first);
      final title = _text(f['title']).isNotEmpty
          ? _text(f['title'])
          : _stripExt(name.split('/').last);
      final durationMs = variants
          .map((v) => _parseLength(v['length']))
          .firstWhere((ms) => ms > 0, orElse: () => 0);
      tracks.add((
        _trackNo(f['track']),
        name,
        SourceTrack(
          sourceId: id,
          // identifier/文件名：同一个 item 里的文件名唯一，拼起来全局唯一。
          remoteId: '$identifier/$name',
          title: title,
          artist: _firstNonEmpty(
              [_text(f['artist']), _text(f['creator']), itemCreator]),
          album: _text(f['album']).isNotEmpty ? _text(f['album']) : itemTitle,
          durationMs: durationMs,
          streamUrl: stream.url,
          downloadUrl: options.first.url,
          coverUrl: _coverUrl(identifier),
          license: license,
          pageUrl: 'https://archive.org/details/$identifier',
          downloadOptions: options,
        ),
      ));
    }
    // 有音轨号按音轨号，没有的排后面按文件名——IA 的文件清单本身没有
    // 顺序保证。
    tracks.sort((a, b) {
      final byNo = a.$1.compareTo(b.$1);
      return byNo != 0 ? byNo : a.$2.compareTo(b.$2);
    });
    return [for (final t in tracks) t.$3];
  }

  // ---- HTTP ----

  Future<Map<String, dynamic>> _getJson(Uri uri) async {
    final SourceHttpResponse response;
    try {
      response = await _http.get(uri, headers: {'User-Agent': _userAgent});
    } on SourceHttpException {
      throw SourceException(SourceException.network, yxTr('网络错误，曲源暂不可用'));
    }
    if (response.status == 429) {
      throw SourceException(
          SourceException.quota, yxTr('Internet Archive 限流（429）'));
    }
    if (response.status != 200) {
      throw SourceException(
          SourceException.network,
          yxTr('Internet Archive 返回 HTTP {status}',
              {'status': response.status}));
    }
    final Object? decoded;
    try {
      decoded = jsonDecode(response.body);
    } on FormatException {
      throw SourceException(
          SourceException.badResponse, yxTr('Internet Archive 响应不是合法 JSON'));
    }
    if (decoded is! Map<String, dynamic>) {
      throw SourceException(
          SourceException.badResponse, yxTr('Internet Archive 响应不是 JSON 对象'));
    }
    return decoded;
  }
}

// ---- 字段工具（顶层私有，纯函数） ----

/// 能下载/播放的音频扩展名；别的（jpg / png 频谱图 / torrent / xml）
/// 一律不是曲目。
const _audioExts = {'mp3', 'flac', 'ogg', 'm4a', 'opus', 'wav', 'aiff', 'aif'};

String? _audioExt(String name) {
  final dot = name.lastIndexOf('.');
  if (dot < 0) return null;
  final ext = name.substring(dot + 1).toLowerCase();
  return _audioExts.contains(ext) ? ext : null;
}

String _stripExt(String name) {
  final dot = name.lastIndexOf('.');
  return dot > 0 ? name.substring(0, dot) : name;
}

/// 档位排序分：无损最高（FLAC 压过 WAV——WAV 不用于存储），有损按码率。
/// IA 的 format 写法："Flac" / "24bit Flac" / "VBR MP3" / "128Kbps MP3" /
/// "64Kbps MP3" / "Ogg Vorbis" / "MP3"（原件，不知码率）。
int _rank(DownloadSpec o) {
  if (o.format == 'flac') return 1000;
  if (o.isLossless) return 900;
  final q = o.quality ?? '';
  final kbps = RegExp(r'(\d+)\s*Kbps', caseSensitive: false).firstMatch(q);
  if (kbps != null) return int.parse(kbps.group(1)!);
  if (q.toUpperCase().contains('VBR')) return 220; // IA 的 VBR MP3 ≈ V0
  if (o.format == 'ogg') return 160;
  return 192; // 码率不明的原件：按常见的 192k 估
}

/// 给 UI 的音质标签：IA 的 format 字段原样（"VBR MP3" / "Flac"），
/// 没有就用扩展名。
String _qualityLabel(Map<String, dynamic> file) {
  final format = asString(file['format']);
  return format.isNotEmpty ? format : (_audioExt(asString(file['name'])) ?? '');
}

/// 下载直链：`https://archive.org/download/<id>/<path>`，path 每段单独
/// 编码（文件名里常有空格、#、中文；子目录的 / 要保留）。
String _fileUrl(String identifier, String name) => Uri(
      scheme: 'https',
      host: 'archive.org',
      pathSegments: ['download', identifier, ...name.split('/')],
    ).toString();

String _coverUrl(String identifier) =>
    'https://archive.org/services/img/$identifier';

/// 许可链接：只认 creativecommons.org 的（搜索已经按它过滤了，item 的
/// metadata 里也照这个标准取）；别的当没有。
String? _licenseOf(Object? v) {
  final url = _text(v);
  return url.contains('creativecommons.org') ? url : null;
}

/// IA 的文本字段可能是字符串也可能是数组（多个 creator）：数组拼成
/// 「A / B」。
String _text(Object? v) {
  if (v is String) return v.trim();
  if (v is List) {
    return v
        .whereType<String>()
        .map((s) => s.trim())
        .where((s) => s.isNotEmpty)
        .join(' / ');
  }
  return '';
}

String _firstNonEmpty(List<String> values) =>
    values.firstWhere((s) => s.isNotEmpty, orElse: () => '');

/// "92.02"（秒）或 "01:32" / "1:02:03"（时分秒）→ 毫秒；认不出 → 0。
int _parseLength(Object? v) {
  final s = v is num ? '$v' : _text(v);
  if (s.isEmpty) return 0;
  if (s.contains(':')) {
    var total = 0.0;
    for (final part in s.split(':')) {
      final n = double.tryParse(part);
      if (n == null) return 0;
      total = total * 60 + n;
    }
    return (total * 1000).round();
  }
  final seconds = double.tryParse(s);
  return seconds == null ? 0 : (seconds * 1000).round();
}

/// "3" / "03" / "3/12" → 3；没有或认不出排到最后。
int _trackNo(Object? v) {
  final m = RegExp(r'^\s*(\d+)').firstMatch(_text(v));
  return m == null ? 1 << 30 : int.parse(m.group(1)!);
}

class _Cached<T> {
  const _Cached(this.value, this.expiresMs);
  final T value;
  final int expiresMs;
}
