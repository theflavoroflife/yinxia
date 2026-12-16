// design.md §19.5.3：百度网盘的目录、读取和写入；§19.10.1：当同步位置。
//
// 路径约定：StorageProvider 说的「相对账号根」在这里是相对应用目录
// `/apps/<应用名>/`（网盘里显示为「我的应用数据/<应用名>」）。开放平台只让第三方
// 应用碰这一层（2026-06-03 之后建的应用连列别的目录都不行），所以账号根就是它：
// 要听别的目录里的歌，先用百度网盘客户端把文件移进来。
//
// 接口都要带 access_token（查询参数）和 `User-Agent: pan.baidu.com`；出错时 HTTP
// 状态码常常仍是 200，要看正文里的 errno（pcs 那组接口叫 error_code）。
//
//   列目录   GET  xpan/file?method=list&dir=&start=&limit=1000
//   递归     GET  xpan/multimedia?method=listall&path=&recursion=1&start=<cursor>&limit=1000
//   元数据   GET  xpan/file?method=meta&path=&dlink=1
//            GET  xpan/multimedia?method=filemetas&fsids=[..]&dlink=1
//   下载     GET  <dlink>&access_token=…   会 302 到 CDN；支持 Range；链接约 8 小时有效
//   建目录   POST xpan/file?method=create   path=&isdir=1&rtype=0
//   上传     GET  d.pcs.baidu.com …/pcs/file?method=locateupload 问上传域名，
//            POST <域名>/rest/2.0/pcs/file?method=upload  multipart，单步 ≤ 2 GB
//   删除     POST xpan/file?method=filemanager&opera=delete   async=0&filelist=["…"]
//
// 非会员下载限速：并发 1、每秒 2 个请求；listall 官方建议每分钟不超过 8–10 次，
// 分页之间再停一下（[listAllGap]）。
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:yinxia/l10n/yx_l10n.dart';

import 'http_factory.dart';
import 'rate_limiter.dart';
import 'storage_provider.dart';

class BaiduProvider extends StorageProvider {
  /// 不传 [client] 时直连。走不走代理由 AccountRepository 按「网络代理」设置
  /// 决定（design.md §19.2 #23，FR-7.7），它建的连接池会带 findProxy 传进来。
  BaiduProvider(this._token,
      {required String appName,
      HttpClient? client,
      Uri? endpoint,
      Uri? locateEndpoint,
      this.listAllGap = const Duration(seconds: 2),
      this.pageLimit = 1000})
      : _client = client ?? storageHttpClient(),
        _endpoint = endpoint ?? Uri.https('pan.baidu.com'),
        _locateEndpoint = locateEndpoint ?? Uri.https('d.pcs.baidu.com'),
        _app = '/apps/$appName',
        _appName = appName;

  final Future<String> Function({required bool forceRefresh}) _token;
  final HttpClient _client;

  /// 接口 origin（xpan 那组）；测试指向本地 HttpServer。
  final Uri _endpoint;

  /// 问上传域名的接口 origin（固定 d.pcs.baidu.com，和上面不是一个主机）。
  final Uri _locateEndpoint;
  final String _app;
  final String _appName;

  /// listall 两次分页之间停多久。
  final Duration listAllGap;

  /// list / listall 每页要多少条（接口上限 1000）；用例调小来测翻页。
  final int pageLimit;

  final _limiter = StorageRateLimiter(2);

  /// 建过 / 确认过的目录（相对应用目录；'' 是应用目录本身）。
  final _dirs = <String>{};

  /// fs_id → 下载链接。链接约 8 小时有效，一次扫描里同一首歌要读好几段，不用
  /// 每段都去问一遍；报 31360（过期）时清掉重问。
  final _dlinks = <String, String>{};

  static const _timeout = Duration(seconds: 20);
  static const _userAgent = 'pan.baidu.com';
  static const _maxUpload = 2 * 1024 * 1024 * 1024;

  String get appName => _appName;

  @override
  String get kind => 'baidu';

  @override
  StorageCaps get caps => const StorageCaps(
      canWrite: true, rangeRead: true, maxConcurrent: 1, requestsPerSec: 2);

  @override
  Future<void> ensureAuthorized() async {
    await account();
  }

  /// 当前令牌对应的账号：uk（用户 ID，一串数字）和网盘昵称。
  Future<({String uk, String name})> account() async {
    final json = await _json(
        'GET', 'xpan/nas', {'method': 'uinfo', 'vip_version': 'v2'});
    final uk = json['uk'];
    final id = uk is int
        ? '$uk'
        : uk is String && int.tryParse(uk) != null
            ? uk
            : null;
    if (id == null) {
      throw StorageException(StorageErrorCode.protocol, yxTr('百度网盘没有返回账号信息'));
    }
    final name = json['netdisk_name'] ?? json['baidu_name'];
    return (
      uk: id,
      name: name is String && name.isNotEmpty
          ? name
          : yxTr('百度用户{id}', {'id': id}),
    );
  }

  String _absolute(String path) => path.isEmpty ? _app : '$_app/$path';

  /// 接口给的是绝对路径；去掉应用目录前缀变回「相对账号根」。
  static String _relative(String app, String absolute) {
    if (absolute == app) return '';
    if (absolute.startsWith('$app/')) return absolute.substring(app.length + 1);
    return absolute.substring(absolute.lastIndexOf('/') + 1);
  }

  RemoteEntry _entry(Map<String, dynamic> item) {
    final fsId = item['fs_id'];
    return RemoteEntry(_relative(_app, item['path'] as String? ?? ''),
        label: item['server_filename'] as String?,
        isDir: item['isdir'] == 1,
        size: (item['size'] as num?)?.toInt() ?? 0,
        mtimeSec: (item['server_mtime'] as num?)?.toInt() ?? 0,
        locator: fsId == null ? null : '$fsId');
  }

  @override
  Future<List<RemoteEntry>> list(String dir, {String? dirLocator}) async {
    final out = <RemoteEntry>[];
    final seen = <String>{};
    var start = 0;
    final limit = pageLimit;
    while (true) {
      final data = await _json('GET', 'xpan/file', {
        'method': 'list',
        'dir': _absolute(dir),
        'start': '$start',
        'limit': '$limit',
      });
      final items = (data['list'] as List?) ?? const [];
      var fresh = 0;
      for (final item in items) {
        final entry = _entry(item as Map<String, dynamic>);
        if (entry.locator != null && !seen.add(entry.locator!)) continue;
        out.add(entry);
        fresh++;
      }
      // 不满一页就是最后一页；满一页却一个新条目都没有（服务端没往前翻）也停。
      if (items.length < limit || fresh == 0) break;
      start += limit;
    }
    return out;
  }

  /// 递归枚举走 listall：一次 1000 条、不用一层层列目录。按官方建议在两次
  /// 分页之间停一会儿；被频控（31034）时 StorageRateLimiter 按 retryAfter 重试。
  @override
  Stream<RemoteEntry> walk(String dir, {String? dirLocator}) async* {
    var start = '0';
    final cursors = <String>{};
    while (true) {
      final data = await _json('GET', 'xpan/multimedia', {
        'method': 'listall',
        'path': _absolute(dir),
        'recursion': '1',
        'start': start,
        'limit': '$pageLimit',
      });
      for (final item in (data['list'] as List?) ?? const []) {
        final entry = _entry(item as Map<String, dynamic>);
        if (entry.path.isNotEmpty) yield entry;
      }
      if (data['has_more'] != 1) return;
      final cursor = '${data['cursor'] ?? ''}';
      if (cursor.isEmpty || cursor == 'null' || !cursors.add(cursor)) {
        throw StorageException(StorageErrorCode.protocol, yxTr('百度网盘目录分页重复'));
      }
      start = cursor;
      if (listAllGap > Duration.zero) await Future<void>.delayed(listAllGap);
    }
  }

  @override
  Future<RemoteEntry?> stat(String path) async {
    if (path.isEmpty) {
      return RemoteEntry(path,
          size: 0, mtimeSec: 0, isDir: true, label: _appName);
    }
    try {
      final data = await _json('GET', 'xpan/file', {
        'method': 'meta',
        'path': _absolute(path),
        'dlink': '1',
      });
      final items = data['list'] as List?;
      return items == null || items.isEmpty
          ? null
          : _entry(items.first as Map<String, dynamic>);
    } on StorageException catch (e) {
      if (e.code == StorageErrorCode.notFound) return null;
      rethrow;
    }
  }

  /// 下载链接：有 fs_id 就按 id 问（filemetas，最多 100 个一批），没有就按路径问。
  Future<String> _dlink(RemoteEntry file) async {
    final id = file.locator;
    final cached = id == null ? null : _dlinks[id];
    if (cached != null) return cached;
    final data = id != null && id.isNotEmpty
        ? await _json('GET', 'xpan/multimedia',
            {'method': 'filemetas', 'fsids': '[$id]', 'dlink': '1'})
        : await _json('GET', 'xpan/file',
            {'method': 'meta', 'path': _absolute(file.path), 'dlink': '1'});
    final items = data['list'] as List?;
    final link = items == null || items.isEmpty
        ? null
        : (items.first as Map<String, dynamic>)['dlink'];
    if (link is! String || link.isEmpty) {
      throw StorageException(StorageErrorCode.notFound, yxTr('找不到百度网盘文件'));
    }
    if (id != null && id.isNotEmpty) _dlinks[id] = link;
    return link;
  }

  @override
  Future<RemoteBody> openRead(RemoteEntry file,
      {int? start, int? endInclusive}) async {
    final range = start != null || endInclusive != null;
    final header = range ? 'bytes=${start ?? 0}-${endInclusive ?? ''}' : null;
    final first = start ?? 0;
    final last = endInclusive ?? file.size - 1;
    final expected = range ? last - first + 1 : file.size;
    var link = await _dlink(file);
    var refreshed = false;
    for (var attempt = 0;; attempt++) {
      final response = await _download(link, header);
      // 下载出错时百度回 JSON（31360 链接过期、-6 令牌失效……）而不是音频。
      if (response.headers.contentType?.mimeType == 'application/json') {
        final json = await _readJson(response, status: response.statusCode);
        final errno = _errnoOf(json) ?? 0;
        if (errno == 31360 && attempt < 2 && file.locator != null) {
          _dlinks.remove(file.locator);
          link = await _dlink(file);
          continue;
        }
        final failure = _failure(errno, json['errmsg'] ?? json['error_msg']);
        if (failure.code == StorageErrorCode.authRequired && !refreshed) {
          refreshed = true;
          await _token(forceRefresh: true);
          link = await _dlink(file);
          continue;
        }
        throw failure;
      }
      if ((range &&
              (response.statusCode != 206 ||
                  response.headers.value(HttpHeaders.contentRangeHeader) !=
                      'bytes $first-$last/${file.size}')) ||
          (!range && response.statusCode != 200) ||
          (response.contentLength >= 0 && response.contentLength != expected)) {
        await response.listen(null).cancel();
        throw StorageException(
            StorageErrorCode.protocol, yxTr('百度网盘返回的音频区间与曲库不符，请重扫'));
      }
      return RemoteBody(response.timeout(_timeout),
          totalLength: file.size,
          contentLength: expected,
          contentType: response.headers.contentType?.mimeType);
    }
  }

  /// 一层层建目录；应用目录本身也算一层（新注册的应用第一次用时它可能还
  /// 不存在）。已经有的（-8）当成功；建过的记下来，整理一轮里不重复问。
  @override
  Future<void> mkdirs(String dir) async {
    final keys = <String>[''];
    var at = '';
    for (final segment in dir.split('/')) {
      if (segment.isEmpty) continue;
      at = at.isEmpty ? segment : '$at/$segment';
      keys.add(at);
    }
    for (final key in keys) {
      if (!_dirs.add(key)) continue;
      try {
        await _json('POST', 'xpan/file', const {'method': 'create'},
            body: _form({'path': _absolute(key), 'isdir': '1', 'rtype': '0'}),
            contentType: 'application/x-www-form-urlencoded');
      } on StorageException catch (error) {
        // -8 = 已经有同名目录：当成功（目录确实在，记住它）。同名的是文件时
        // 后面上传 / 列目录会报错。
        if (error.code != StorageErrorCode.conflict) {
          _dirs.remove(key);
          rethrow;
        }
      }
    }
  }

  @override
  Future<void> writeFile(String path, Uint8List data) async {
    if (data.length > _maxUpload) {
      throw StorageException(
          StorageErrorCode.unsupported, yxTr('百度网盘单步上传最大 2 GB'));
    }
    final slash = path.lastIndexOf('/');
    await mkdirs(slash < 0 ? '' : path.substring(0, slash));
    final absolute = _absolute(path);
    final uploadId = _hex(8);
    // 上传域名不能写死：每次上传前问一次（结果约 60 秒有效）。官方说 uploadid 是
    // 预上传的 id，单步上传没有预上传，这里自己编一个、两处传一样的。
    final located =
        await _call('GET', '/rest/2.0/pcs/file', base: _locateEndpoint, query: {
      'method': 'locateupload',
      'appid': '250528',
      'path': absolute,
      'uploadid': uploadId,
      'upload_version': '2.0',
    });
    final server = _uploadServer(located);
    final boundary = 'yinxia-${_hex(12)}';
    final name = path.substring(slash + 1);
    final body = BytesBuilder(copy: false)
      ..add(utf8.encode('--$boundary\r\n'
          'Content-Disposition: form-data; name="file"; filename="$name"\r\n'
          'Content-Type: application/octet-stream\r\n\r\n'))
      ..add(data)
      ..add(utf8.encode('\r\n--$boundary--\r\n'));
    await _call('POST', '/rest/2.0/pcs/file',
        base: server,
        query: {
          'method': 'upload',
          'path': absolute,
          'ondup': 'overwrite',
          'uploadid': uploadId,
        },
        body: body.takeBytes(),
        contentType: 'multipart/form-data; boundary=$boundary');
  }

  /// 从 locateupload 的结果里挑一个上传域名：优先 HTTPS；http 只接受回环地址
  /// （测试用的假服务）。
  static Uri _uploadServer(Map<String, dynamic> located) {
    final candidates = [
      for (final group in const ['servers', 'bak_servers'])
        for (final server in (located[group] as List?) ?? const [])
          if (server is Map && server['server'] is String)
            server['server'] as String,
    ];
    for (final candidate in candidates) {
      final uri = Uri.tryParse(candidate);
      if (uri == null || uri.host.isEmpty) continue;
      if (uri.scheme == 'https' ||
          (uri.scheme == 'http' && _loopback(uri.host))) {
        return uri;
      }
    }
    throw StorageException(StorageErrorCode.protocol, yxTr('百度网盘没有给出可用的上传域名'));
  }

  static bool _loopback(String host) =>
      host == 'localhost' || host == '127.0.0.1' || host == '::1';

  @override
  Future<void> delete(String path) async {
    final data = await _json(
        'POST', 'xpan/file', const {'method': 'filemanager', 'opera': 'delete'},
        body: _form({
          'async': '0',
          'filelist': jsonEncode([_absolute(path)])
        }),
        contentType: 'application/x-www-form-urlencoded');
    final info = data['info'];
    if (info is List && info.isNotEmpty && info.first is Map) {
      final errno = (info.first as Map)['errno'];
      if (errno is int && errno != 0) throw _failure(errno, null);
    }
  }

  static List<int> _form(Map<String, String> fields) =>
      utf8.encode(Uri(queryParameters: fields).query);

  static String _hex(int bytes) {
    final random = Random.secure();
    return List.generate(
            bytes, (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0'))
        .join();
  }

  // —— HTTP ——

  /// xpan 那组接口（pan.baidu.com/rest/2.0/xpan/…）。
  Future<Map<String, dynamic>> _json(
      String method, String path, Map<String, String> query,
      {List<int>? body, String? contentType}) async {
    final data = await _call(method, '/rest/2.0/$path',
        query: query, body: body, contentType: contentType);
    final errno = _errnoOf(data) ?? 0;
    if (errno == 0) return data;
    throw _failure(errno, data['errmsg'] ?? data['error_msg']);
  }

  /// 发一个 JSON 接口请求：令牌失效类错误（errno）用新令牌再试一次。
  Future<Map<String, dynamic>> _call(String method, String path,
      {Uri? base,
      required Map<String, String> query,
      List<int>? body,
      String? contentType}) async {
    for (final refresh in [false, true]) {
      final response = await _request(method, path,
          base: base ?? _endpoint,
          query: query,
          refresh: refresh,
          body: body,
          contentType: contentType);
      final json = await _readJson(response, status: response.statusCode);
      final errno = _errnoOf(json) ?? 0;
      if (errno == 0) return json;
      final failure = _failure(errno, json['errmsg'] ?? json['error_msg']);
      if (failure.code == StorageErrorCode.authRequired && !refresh) continue;
      throw failure;
    }
    throw StateError('百度网盘请求未完成');
  }

  Future<HttpClientResponse> _request(String method, String path,
          {required Uri base,
          required Map<String, String> query,
          required bool refresh,
          List<int>? body,
          String? contentType}) =>
      _limiter.run(() async {
        try {
          final token = await _token(forceRefresh: refresh);
          final uri = base
              .resolve(path)
              .replace(queryParameters: {...query, 'access_token': token});
          final request = await _client.openUrl(method, uri).timeout(_timeout);
          request.followRedirects = false;
          request.headers.set(HttpHeaders.userAgentHeader, _userAgent);
          request.headers.set(HttpHeaders.acceptEncodingHeader, 'identity');
          if (body != null) {
            request.headers.set(HttpHeaders.contentTypeHeader, contentType!);
            request.contentLength = body.length;
            request.add(body);
          }
          return await request.close().timeout(_timeout, onTimeout: () {
            request.abort();
            throw StorageException(StorageErrorCode.offline, yxTr('连接百度网盘超时'));
          });
        } on SocketException {
          throw StorageException(StorageErrorCode.offline, yxTr('无法连接百度网盘'));
        } on HandshakeException {
          throw StorageException(
              StorageErrorCode.offline, yxTr('无法验证百度网盘的 HTTPS 连接'));
        } on HttpException {
          throw StorageException(
              StorageErrorCode.protocol, yxTr('百度网盘的 HTTP 连接中断'));
        }
      });

  /// 下载链接本身带签名，只补 access_token；跟着 302 走（Range / UA 头会带过去）。
  Future<HttpClientResponse> _download(String link, String? range) =>
      _limiter.run(() async {
        try {
          final token = await _token(forceRefresh: false);
          final uri = Uri.parse(link).replace(queryParameters: {
            ...Uri.parse(link).queryParameters,
            'access_token': token
          });
          final request = await _client.getUrl(uri).timeout(_timeout);
          request.followRedirects = true;
          request.headers.set(HttpHeaders.userAgentHeader, _userAgent);
          request.headers.set(HttpHeaders.acceptEncodingHeader, 'identity');
          if (range != null) {
            request.headers.set(HttpHeaders.rangeHeader, range);
          }
          return await request.close().timeout(_timeout, onTimeout: () {
            request.abort();
            throw StorageException(StorageErrorCode.offline, yxTr('连接百度网盘超时'));
          });
        } on SocketException {
          throw StorageException(StorageErrorCode.offline, yxTr('无法连接百度网盘'));
        } on HandshakeException {
          throw StorageException(
              StorageErrorCode.offline, yxTr('无法验证百度网盘的 HTTPS 连接'));
        } on HttpException {
          throw StorageException(
              StorageErrorCode.protocol, yxTr('百度网盘的 HTTP 连接中断'));
        }
      });

  static Future<Map<String, dynamic>> _readJson(HttpClientResponse response,
      {required int status}) async {
    try {
      final text =
          await response.timeout(_timeout).transform(utf8.decoder).join();
      if (text.isEmpty) return const {};
      final json = jsonDecode(text);
      if (json is! Map) throw const FormatException('not an object');
      return json.cast<String, dynamic>();
    } on FormatException {
      if (status != 200) throw _httpFailure(status);
      throw StorageException(StorageErrorCode.protocol, yxTr('百度网盘返回了无法读取的响应'));
    } on TimeoutException {
      throw StorageException(StorageErrorCode.offline, yxTr('连接百度网盘超时'));
    }
  }

  static int? _errnoOf(Map<String, dynamic> json) {
    final code = json['errno'] ?? json['error_code'];
    return code is int ? code : null;
  }

  static StorageException _httpFailure(int status) => StorageException(
      switch (status) {
        401 || 403 => StorageErrorCode.authRequired,
        404 => StorageErrorCode.notFound,
        429 => StorageErrorCode.rateLimited,
        >= 500 => StorageErrorCode.offline,
        _ => StorageErrorCode.protocol,
      },
      yxTr('百度网盘请求失败（HTTP {status}）', {'status': status}));

  /// errno → 异常。开放平台的错误码须知说同一个数字未必对应同一个接口，这里
  /// 按公共错误码表 + 各接口页的说明归类，拿不准的一律 protocol、把数字带出去。
  static StorageException _failure(int errno, String? message) {
    final (code, text, wait) = switch (errno) {
      -6 || 20016 || 20017 || 31045 => (
          StorageErrorCode.authRequired,
          yxTr('百度网盘登录已失效，请重新授权'),
          null
        ),
      -3 || -9 || 31066 => (
          StorageErrorCode.notFound,
          yxTr('百度网盘上没有这个文件或目录'),
          null
        ),
      -8 || 31061 => (
          StorageErrorCode.conflict,
          yxTr('百度网盘上已经有同名的文件或目录'),
          null
        ),
      -10 => (StorageErrorCode.quota, yxTr('百度网盘空间已满'), null),
      31034 || 20012 => (
          StorageErrorCode.rateLimited,
          yxTr('百度网盘请求太频繁，稍后再试'),
          const Duration(seconds: 10)
        ),
      111 => (
          StorageErrorCode.rateLimited,
          yxTr('百度网盘正在处理别的操作，稍后再试'),
          const Duration(seconds: 5)
        ),
      // 6：不允许接入用户数据，官方建议 10 分钟后再试。
      6 => (
          StorageErrorCode.rateLimited,
          yxTr('百度网盘暂时不允许访问，请稍后再试'),
          const Duration(minutes: 10)
        ),
      20013 || 20020 || 31024 || 42213 => (
          StorageErrorCode.unsupported,
          yxTr('此百度网盘应用没有这个权限（errno {errno}）', {'errno': errno}),
          null
        ),
      _ => (
          StorageErrorCode.protocol,
          yxTr('百度网盘请求失败（errno {errno}）', {'errno': errno}),
          null
        ),
    };
    final full = message is String && message.isNotEmpty
        ? yxTr('{text}，{detail}', {'text': text, 'detail': message})
        : text;
    return StorageException(code, full, retryAfter: wait);
  }

  @override
  void close() => _client.close(force: true);
}
