// §13.2 的 JamendoSource，v1 唯一曲源（requirements §11.6 的默认决策）。
//
// 职责边界：拼 API 参数、把响应字段收成 SourceTrack、缓存、错误翻译。
// 合规（限速/并发/重试/UA）不在这一层——包在传输层外面的是
// ThrottledSourceHttpClient，UA 在 _getJson 里带上，任何曲源都该被同一套
// 规矩罩住。
//
// **一个字节的真实网络流量都不会在用例里产生**：http 是注入的接口
// （SourceHttpClient），用假实现顶替，和核心侧 test_http_client 一个思路。
// 响应字段按 §13.2 的契约写死；真接 Jamendo 时若字段对不上，改这里和
// §13.2 一起改。
library;

import 'dart:convert';

import 'package:yinxia/l10n/yx_l10n.dart';

import '../../../core/models/json.dart';
import 'music_source.dart';
import 'source_http.dart';

class JamendoSource implements MusicSource {
  JamendoSource({
    required SourceHttpClient http,
    required String clientId,
    required String appVersion,
    String? contact,
    this.searchCacheTtl = const Duration(hours: 24),
    this.browseCacheTtl = const Duration(minutes: 2),
    int Function()? nowMs,
  })  : _clientId = clientId,
        _http = http,
        _nowMs = nowMs ?? (() => DateTime.now().millisecondsSinceEpoch),
        _userAgent = contact == null || contact.isEmpty
            ? 'Yinxia/$appVersion'
            : 'Yinxia/$appVersion (+$contact)';

  /// §6.4 写了两个数：「搜索结果内存缓存 2 分钟；同一关键词 24h 内不重复
  /// 请求」。后半句把前半句整个盖住了——既然同关键词 24 小时内都不许再发
  /// 请求，2 分钟的条目就永远等不到被刷新的机会。落地的取舍是：**搜索页
  /// 缓存 24h**（直接满足"不重复请求"），**浏览（browse）缓存 2 分钟**（那句
  /// 2 分钟对它仍然成立）。想改的话两个 TTL 都是构造参数。
  final Duration searchCacheTtl;
  final Duration browseCacheTtl;

  static const _apiHost = 'api.jamendo.com';

  final SourceHttpClient _http;
  final String _clientId;
  final String _userAgent;
  final int Function() _nowMs;

  /// key → (页, 过期时刻 ms)。不设上限：搜索关键词的量级是"用户手动敲
  /// 过的词"，几十条撑死；真要担心，P1 再换 LRU。
  final _cache = <String, _CacheEntry>{};

  @override
  String get id => 'jamendo';

  @override
  String get displayName => 'Jamendo';

  /// config.json 的 sources.jamendo.clientId 配了没有。没配的时候发现页
  /// 直接不展示这个源，而不是等用户搜索了才报错。
  bool get configured => _clientId.isNotEmpty;

  @override
  Future<SearchPage> search(String query,
      {int offset = 0, int limit = 20}) async {
    // 空关键词不惊动服务端——UI 的搜索框清空时也会走到这里。
    final keyword = query.trim();
    if (keyword.isEmpty) {
      return SearchPage(items: const [], offset: offset, limit: limit);
    }
    _requireConfigured();
    // 关键词大小写不敏感：'Rock' 和 'rock' 对 Jamendo 是同一批结果，
    // 当成同一个缓存键，省一次请求也省一条配额。
    final key = 'search|${keyword.toLowerCase()}|$offset|$limit';
    return _page(
      key: key,
      ttl: searchCacheTtl,
      offset: offset,
      limit: limit,
      params: {
        'search': keyword,
        'include': 'musicinfo',
        'audioformat': 'mp31',
      },
    );
  }

  @override
  Future<List<SourceTrack>> browse({String? tag}) async {
    _requireConfigured();
    final key = 'browse|${tag ?? ''}|0|20';
    final page = await _page(
      key: key,
      ttl: browseCacheTtl,
      offset: 0,
      limit: 20,
      params: {
        if (tag != null && tag.isNotEmpty) 'tags': tag,
        'include': 'musicinfo',
        'audioformat': 'mp31',
      },
    );
    return page.items;
  }

  @override
  Future<Uri> resolveStream(SourceTrack track) async {
    if (track.streamUrl.isEmpty) {
      // 搜索结果里就该有（audio 字段）；没有说明响应结构和契约对不上。
      throw SourceException(SourceException.badResponse, yxTr('这条结果没有试听地址'));
    }
    return Uri.parse(track.streamUrl);
  }

  @override
  Future<DownloadSpec> resolveDownload(
      SourceTrack track, QualityTier tier) async {
    if (!track.canDownload) {
      throw SourceException(
          SourceException.notDownloadable, yxTr('该曲目不提供下载，仅可试听'));
    }
    // Jamendo 的 audiodownload 只有 mp3 一档（audioformat 只影响试听流的
    // 码率），tier 在这儿只是给 UI 的标签；真有无损可选的源（P1 多源聚合）
    // 才需要按 tier 换 URL。
    return DownloadSpec(url: track.downloadUrl!, format: 'mp3', quality: 'mp3');
  }

  /// Jamendo 的结果本来就是单曲。
  @override
  Future<List<SourceTrack>> tracksOf(SourceTrack track) async => [track];

  // ---- 内部 ----

  Future<SearchPage> _page({
    required String key,
    required Duration ttl,
    required int offset,
    required int limit,
    required Map<String, String> params,
  }) async {
    final cached = _cache[key];
    if (cached != null && cached.expiresMs > _nowMs()) {
      return cached.page;
    }
    final decoded = await _getJson('tracks', {
      ...params,
      'limit': '$limit',
      'offset': '$offset',
      // 不带它 headers 里只有 results_count（**本页**条数），没有总数。
      'fullcount': 'true',
    });
    final page = _parsePage(decoded, offset: offset, limit: limit);
    _cache[key] = _CacheEntry(page, _nowMs() + ttl.inMilliseconds);
    return page;
  }

  /// 发一次 API 请求并解 JSON。4xx/5xx 是"拿到了的响应"，按 §6.5 的同一
  /// 立场处理：429 翻译成 quota，其余非 200 翻译成 network——对用户来说
  /// Jamendo 挂了和网线掉了是同一句「曲源暂不可用」。
  Future<Map<String, dynamic>> _getJson(
      String path, Map<String, String> params) async {
    final uri = Uri.https(_apiHost, '/v3.0/$path', {
      ...params,
      'client_id': _clientId,
      'format': 'json',
    });
    final SourceHttpResponse response;
    try {
      response = await _http.get(uri, headers: {'User-Agent': _userAgent});
    } on SourceHttpException {
      throw SourceException(SourceException.network, yxTr('网络错误，曲源暂不可用'));
    }
    if (response.status == 429) {
      throw SourceException(
          SourceException.quota, yxTr('Jamendo 限流/额度耗尽（429）'));
    }
    if (response.status != 200) {
      throw SourceException(SourceException.network,
          yxTr('Jamendo 返回 HTTP {status}', {'status': response.status}));
    }
    final Object? decoded;
    try {
      decoded = jsonDecode(response.body);
    } on FormatException {
      throw SourceException(
          SourceException.badResponse, yxTr('Jamendo 响应不是合法 JSON'));
    }
    if (decoded is! Map<String, dynamic>) {
      throw SourceException(
          SourceException.badResponse, yxTr('Jamendo 响应不是 JSON 对象'));
    }
    return decoded;
  }

  SearchPage _parsePage(Object? decoded,
      {required int offset, required int limit}) {
    if (decoded is! Map<String, dynamic>) {
      throw SourceException(
          SourceException.badResponse, yxTr('Jamendo 响应不是 JSON 对象'));
    }
    // Jamendo 把状态放在 body 的 headers 里而不是 HTTP 状态码里：
    // {"headers":{"status":"success","results_count":N,
    //   "results_fullcount":M},"results":[…]}。
    // status 不是 success 时（比如 clientId 无效）按 badResponse 处理——
    // 结构还是对的，是"这次请求的内容"不对。
    // 总数是 results_fullcount（请求带 fullcount=true 才有）；results_count
    // 只是本页条数，拿它当总数的话第一页就判「没有更多」。没有总数时
    // SearchPage.hasMore 按「这页满没满」推断。
    final headers = decoded['headers'];
    int? totalCount;
    if (headers is Map<String, dynamic>) {
      final status = asString(headers['status']);
      if (status.isNotEmpty && status != 'success') {
        throw SourceException(SourceException.badResponse,
            yxTr('Jamendo API 状态: {status}', {'status': status}));
      }
      totalCount = asIntOrNull(headers['results_fullcount']);
    }
    final results = decoded['results'];
    if (results is! List) {
      throw SourceException(
          SourceException.badResponse, yxTr('Jamendo 响应里没有 results 数组'));
    }
    return SearchPage(
      items: [
        for (final row in results)
          if (row is Map<String, dynamic>) _parseTrack(row),
      ],
      offset: offset,
      limit: limit,
      totalCount: totalCount,
    );
  }

  /// §13.2 的字段映射。缺字段一律收成空串/null（json.dart 的宽容策略），
  /// 一条结果烂不该让整页搜索失败。
  SourceTrack _parseTrack(Map<String, dynamic> row) {
    final download = asStringOrNull(row['audiodownload']);
    final allowed = asBool(row['audiodownload_allowed']);
    return SourceTrack(
      sourceId: id,
      remoteId: asString(row['id']),
      title: asString(row['name']),
      artist: asString(row['artist_name']),
      album: asString(row['album_name']),
      durationMs: asInt(row['duration']) * 1000,
      streamUrl: asString(row['audio']),
      downloadUrl:
          allowed && download != null && download.isNotEmpty ? download : null,
      coverUrl: asStringOrNull(row['image']),
      license: asStringOrNull(row['license_ccurl']),
      pageUrl: asStringOrNull(row['shareurl']),
    );
  }

  void _requireConfigured() {
    if (!configured) {
      throw SourceException(
          SourceException.unconfigured, yxTr('未配置 sources.jamendo.clientId'));
    }
  }
}

class _CacheEntry {
  const _CacheEntry(this.page, this.expiresMs);
  final SearchPage page;
  final int expiresMs;
}
