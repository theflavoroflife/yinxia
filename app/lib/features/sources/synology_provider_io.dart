// 群晖 QuickConnect 只读音乐源（不写入、不作为同步位置）：
// 通过 global.quickconnect.to/Serv.php 解析 QuickConnect ID（直连优先，连不上自动走
// 官方中转隧道），再通过 DSM FileStation WebAPI（SYNO.API.Auth / List / Download）
// 实现列目录、查元数据与 Range 流式读取音频，直接复用现有 MediaProxy 与离线缓存。
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:yinxia/l10n/yx_l10n.dart';

import 'storage_provider.dart';

/// 规范化用户输入的 QuickConnect ID（兼容直接粘贴 `https://foo.quickconnect.to`
/// 或带区域中转子域的 `https://leving.cn6.quickconnect.cn/`）。
String normalizeQuickConnectId(String raw) {
  var value = raw.trim();
  if (value.isEmpty) return '';
  if (value.contains('://')) {
    final uri = Uri.tryParse(value);
    if (uri != null && uri.host.isNotEmpty) {
      value = uri.host;
    }
  }
  value = value.replaceAll(RegExp(r'/.*$'), '');
  value = value.replaceAll(RegExp(r':\d+$'), '');
  value = value.trim().toLowerCase();
  // 去掉可选区域/直连子域（如 .cn6 / .cn / .sg1 / .direct）与 .quickconnect.(to|cn)。
  value = value.replaceFirst(
    RegExp(r'(\.[a-z0-9-]+)?\.quickconnect\.(to|cn)$'),
    '',
  );
  if (value.isEmpty || !RegExp(r'^[a-z0-9][a-z0-9_-]*$').hasMatch(value)) {
    throw StorageException(
      StorageErrorCode.protocol,
      yxTr('QuickConnect ID 格式不正确'),
    );
  }
  return value;
}

class SynologyProvider extends StorageProvider {
  SynologyProvider({
    required this.qcId,
    required this.username,
    required this.password,
    HttpClient? client,
    Uri? discoveryEndpoint,
    Uri? directBase,
  })  : _client = client ?? _defaultClient(),
        _discoveryEndpoint = discoveryEndpoint ??
            Uri.parse('https://global.quickconnect.to/Serv.php'),
        _base = directBase;

  final String qcId;
  final String username;
  final String password;
  final HttpClient _client;
  final Uri _discoveryEndpoint;

  Uri? _base;
  String? _sid;
  Future<Uri>? _resolving;
  Future<String>? _loggingIn;

  static HttpClient _defaultClient() {
    final c = HttpClient();
    c.connectionTimeout = const Duration(seconds: 8);
    // 群晖 QuickConnect 直连局域网/公网 IP 时常见自签证书；中转域名本身走 HTTPS。
    c.badCertificateCallback = (_, __, ___) => true;
    return c;
  }

  @override
  String get kind => 'synology';

  @override
  StorageCaps get caps => const StorageCaps(
        canWrite: false,
        rangeRead: true,
        maxConcurrent: 2,
        requestsPerSec: 6,
      );

  @override
  StorageException? get writeBlocked => StorageException(
        StorageErrorCode.unsupported,
        yxTr('群晖 QuickConnect 音乐源仅支持只读浏览和播放'),
      );

  @override
  void close() => _client.close(force: true);

  @override
  Future<void> ensureAuthorized() async {
    await _ensureBase();
    await _login(force: false);
  }

  /// 通过 QuickConnect 发现服务定位可用的 DSM HTTPS 地址。
  Future<Uri> _ensureBase() async {
    final existing = _base;
    if (existing != null) return existing;
    return _resolving ??= () async {
      try {
        final candidates = await _discoverCandidates();
        if (candidates.isEmpty) {
          throw StorageException(
            StorageErrorCode.offline,
            yxTr('未能通过 QuickConnect 找到该群晖 NAS'),
          );
        }
        for (final uri in candidates) {
          if (await _probe(uri)) {
            _base = uri;
            return uri;
          }
        }
        throw StorageException(
          StorageErrorCode.offline,
          yxTr('QuickConnect 已找到设备，但当前无法连接（请确认 NAS 在线且允许外部访问）'),
        );
      } finally {
        _resolving = null;
      }
    }();
  }

  Future<List<Uri>> _discoverCandidates() async {
    final seen = <String>{};
    final out = <Uri>[];
    void addCandidate(String? host, int port, {String scheme = 'https'}) {
      if (host == null || host.trim().isEmpty) return;
      final h = host.trim();
      final isIpv6 = h.contains(':') && !h.startsWith('[');
      final authority = isIpv6 ? '[$h]' : h;
      final uri = Uri(
        scheme: scheme,
        host: authority,
        port: (scheme == 'https' && port == 443) ? null : port,
      );
      if (seen.add(uri.toString())) out.add(uri);
    }

    Future<Map<String, dynamic>> queryServ(
      Uri endpoint,
      Map<String, Object> body,
    ) async {
      final req = await _client.postUrl(endpoint);
      req.headers.contentType = ContentType.json;
      req.write(jsonEncode(body));
      final res = await req.close().timeout(const Duration(seconds: 10));
      final text = await utf8.decodeStream(res);
      if (res.statusCode < 200 || res.statusCode >= 300) {
        throw StorageException(
          StorageErrorCode.offline,
          yxTr('QuickConnect 服务暂时不可用（HTTP {code}）', {'code': res.statusCode}),
        );
      }
      final decoded = jsonDecode(text);
      if (decoded is! Map<String, dynamic>) {
        throw StorageException(
          StorageErrorCode.protocol,
          yxTr('QuickConnect 返回格式异常'),
        );
      }
      return decoded;
    }

    var endpoint = _discoveryEndpoint;
    var info = await queryServ(endpoint, {
      'version': 1,
      'command': 'get_server_info',
      'id': 'dsm_portal_https',
      'serverID': qcId,
      'platform': 'web',
    });
    // 若国际入口未找到且当前用的是 global.quickconnect.to，自动回退试中国区入口。
    if ((info['errno'] as int? ?? -1) != 0 &&
        endpoint.host == 'global.quickconnect.to') {
      final cnEndpoint = Uri.parse('https://global.quickconnect.cn/Serv.php');
      try {
        final cnInfo = await queryServ(cnEndpoint, {
          'version': 1,
          'command': 'get_server_info',
          'id': 'dsm_portal_https',
          'serverID': qcId,
          'platform': 'web',
        });
        if ((cnInfo['errno'] as int? ?? -1) == 0) {
          endpoint = cnEndpoint;
          info = cnInfo;
        }
      } on Object {
        // 忽略中国区回退失败，保持原始错误提示。
      }
    }
    if ((info['errno'] as int? ?? -1) != 0) {
      throw StorageException(
        StorageErrorCode.notFound,
        yxTr('未找到 QuickConnect ID「{id}」对应的群晖设备', {'id': qcId}),
      );
    }

    // 区域调度：若返回了 control_host（如 cn.quickconnect.to），优先切过去查中转信息。
    final env = info['env'] as Map<String, dynamic>? ?? const {};
    final controlHost = (env['control_host'] as String?)?.trim() ?? '';
    if (controlHost.isNotEmpty &&
        controlHost != endpoint.host &&
        endpoint.host.contains('quickconnect')) {
      endpoint = Uri.https(controlHost, '/Serv.php');
      try {
        final regional = await queryServ(endpoint, {
          'version': 1,
          'command': 'get_server_info',
          'id': 'dsm_portal_https',
          'serverID': qcId,
          'platform': 'web',
        });
        if ((regional['errno'] as int? ?? -1) == 0) info = regional;
      } on Object {
        // 忽略区域跳转失败，继续使用首次响应。
      }
    }

    final service = info['service'] as Map<String, dynamic>? ?? const {};
    final server = info['server'] as Map<String, dynamic>? ?? const {};
    final port =
        (service['ext_port'] as int?) ?? (service['port'] as int?) ?? 5001;
    final relayPort = (service['relay_port'] as int?) ?? 443;

    // 1. 先尝试官方直连 DDNS / 外网 IP / 局域网 IP。
    final ddns = server['ddns'] as String?;
    if (ddns != null && ddns.isNotEmpty && ddns != 'NULL') {
      addCandidate(ddns, port);
    }
    final external = server['external'] as Map<String, dynamic>? ?? const {};
    final extIp = external['ip'] as String?;
    if (extIp != null && extIp.isNotEmpty) {
      addCandidate(extIp, port);
    }
    final interfaces = server['interface'] as List? ?? const [];
    for (final iface in interfaces) {
      if (iface is Map<String, dynamic>) {
        final ip = iface['ip'] as String?;
        if (ip != null && ip.isNotEmpty) addCandidate(ip, port);
      }
    }

    // 2. 官方中转隧道候选（未下发 relay_ip 时主动 request_tunnel）。
    final envRelay = (env['relay_host'] as String?)?.trim() ?? '';
    final region = (info['env'] is Map<String, dynamic>)
        ? ((info['env'] as Map<String, dynamic>)['relay_region'] as String? ??
            '')
        : '';
    var relayIp = (service['relay_ip'] as String?)?.trim() ?? '';
    var relayDn = (service['relay_dn'] as String?)?.trim() ?? '';
    if (relayIp.isEmpty && relayDn.isEmpty) {
      try {
        final tunnel = await queryServ(endpoint, {
          'version': 1,
          'command': 'request_tunnel',
          'id': 'dsm_portal_https',
          'serverID': qcId,
          'platform': 'web',
        });
        final tService = tunnel['service'] as Map<String, dynamic>? ?? const {};
        relayIp = (tService['relay_ip'] as String?)?.trim() ?? '';
        relayDn = (tService['relay_dn'] as String?)?.trim() ?? '';
      } on Object {
        // 中转请求失败时仍保留兜底域名。
      }
    }
    if (relayDn.isNotEmpty) {
      addCandidate(relayDn, relayPort == 0 ? 443 : relayPort);
    }
    if (region.isNotEmpty) {
      addCandidate('$qcId.$region.quickconnect.to', 443);
    }
    if (envRelay.isNotEmpty) {
      addCandidate('$qcId.$envRelay', 443);
    }
    addCandidate('$qcId.quickconnect.to', 443);
    addCandidate('$qcId.direct.quickconnect.to', port);
    return out;
  }

  Future<bool> _probe(Uri base) async {
    try {
      final uri = base.replace(
        path: '/webapi/query.cgi',
        queryParameters: const {
          'api': 'SYNO.API.Info',
          'version': '1',
          'method': 'query',
          'query': 'SYNO.API.Auth,SYNO.FileStation.List',
        },
      );
      final req = await _client.getUrl(uri).timeout(const Duration(seconds: 4));
      final res = await req.close().timeout(const Duration(seconds: 4));
      if (res.statusCode != 200) {
        await res.drain<void>();
        return false;
      }
      final body = await utf8.decodeStream(res);
      final decoded = jsonDecode(body);
      return decoded is Map<String, dynamic> && decoded['success'] == true;
    } on Object {
      return false;
    }
  }

  Future<String> _login({required bool force}) async {
    if (!force && _sid != null && _sid!.isNotEmpty) return _sid!;
    return _loggingIn ??= () async {
      try {
        final base = await _ensureBase();
        final uri = base.replace(
          path: '/webapi/auth.cgi',
          queryParameters: {
            'api': 'SYNO.API.Auth',
            'version': '3',
            'method': 'login',
            'account': username,
            'passwd': password,
            'session': 'FileStation',
            'format': 'sid',
          },
        );
        final res = await _getJson(uri);
        final data = res['data'] as Map<String, dynamic>? ?? const {};
        final sid = (data['sid'] as String?)?.trim() ?? '';
        if (sid.isEmpty) {
          throw StorageException(
            StorageErrorCode.authRequired,
            yxTr('群晖登录失败：未返回会话令牌'),
          );
        }
        _sid = sid;
        return sid;
      } finally {
        _loggingIn = null;
      }
    }();
  }

  Future<Map<String, dynamic>> _callApi(
    String path,
    Map<String, String> params,
  ) async {
    for (var attempt = 0; attempt < 2; attempt++) {
      final base = await _ensureBase();
      final sid = await _login(force: attempt > 0);
      final uri = base.replace(
        path: path,
        queryParameters: {...params, '_sid': sid},
      );
      try {
        return await _getJson(uri);
      } on _SynoSessionExpired {
        _sid = null;
        if (attempt == 1) {
          throw StorageException(
            StorageErrorCode.authRequired,
            yxTr('群晖会话已过期，请重试或重新连接'),
          );
        }
      }
    }
    throw StateError('unreachable');
  }

  Future<Map<String, dynamic>> _getJson(Uri uri) async {
    final req = await _client.getUrl(uri).timeout(const Duration(seconds: 15));
    final res = await req.close().timeout(const Duration(seconds: 15));
    final text = await utf8.decodeStream(res);
    if (res.statusCode == 401 || res.statusCode == 403) {
      throw StorageException(
        StorageErrorCode.authRequired,
        yxTr('群晖账号或密码错误'),
      );
    }
    if (res.statusCode < 200 || res.statusCode >= 300) {
      throw StorageException(
        StorageErrorCode.protocol,
        yxTr('群晖接口请求失败（HTTP {code}）', {'code': res.statusCode}),
      );
    }
    final decoded = jsonDecode(text);
    if (decoded is! Map<String, dynamic>) {
      throw StorageException(
        StorageErrorCode.protocol,
        yxTr('群晖接口返回格式异常'),
      );
    }
    if (decoded['success'] != true) {
      final err = decoded['error'] as Map<String, dynamic>? ?? const {};
      final code = err['code'] as int? ?? -1;
      if (code == 105 || code == 106 || code == 107 || code == 119) {
        throw const _SynoSessionExpired();
      }
      if (code == 400 || code == 401 || code == 402) {
        throw StorageException(
          StorageErrorCode.authRequired,
          yxTr('群晖账号或密码错误'),
        );
      }
      if (code == 403 || code == 404 || code == 406) {
        throw StorageException(
          StorageErrorCode.authRequired,
          yxTr('该群晖账号开启了两步验证，请为音匣单独创建未开启两步验证的只读账号'),
        );
      }
      if (code == 408 || code == 418 || code == 419) {
        throw StorageException(
          StorageErrorCode.notFound,
          yxTr('找不到对应的群晖目录或文件'),
        );
      }
      throw StorageException(
        StorageErrorCode.protocol,
        yxTr('群晖接口错误（代码 {code}）', {'code': code}),
      );
    }
    return decoded;
  }

  static String _normalizePath(String raw) {
    final trimmed = raw.trim();
    if (trimmed.isEmpty || trimmed == '/') return '/';
    final withLeading = trimmed.startsWith('/') ? trimmed : '/$trimmed';
    return withLeading.endsWith('/') && withLeading.length > 1
        ? withLeading.substring(0, withLeading.length - 1)
        : withLeading;
  }

  @override
  Future<List<RemoteEntry>> list(String dir, {String? dirLocator}) async {
    final path = _normalizePath(dirLocator ?? dir);
    if (path == '/') {
      final data = await _callApi('/webapi/entry.cgi', const {
        'api': 'SYNO.FileStation.List',
        'version': '2',
        'method': 'list_share',
      });
      final shares =
          ((data['data'] as Map<String, dynamic>?)?['shares'] as List?) ??
              const [];
      return [
        for (final item in shares)
          if (item is Map<String, dynamic>) _toEntry(item, forceDir: true),
      ];
    }

    final entries = <RemoteEntry>[];
    var offset = 0;
    const limit = 1000;
    while (true) {
      final data = await _callApi('/webapi/entry.cgi', {
        'api': 'SYNO.FileStation.List',
        'version': '2',
        'method': 'list',
        'folder_path': path,
        'additional': '["size","time"]',
        'limit': '$limit',
        'offset': '$offset',
      });
      final payload = data['data'] as Map<String, dynamic>? ?? const {};
      final files = payload['files'] as List? ?? const [];
      final total = payload['total'] as int? ?? files.length;
      for (final item in files) {
        if (item is Map<String, dynamic>) entries.add(_toEntry(item));
      }
      offset += files.length;
      if (files.isEmpty || offset >= total) break;
    }
    return entries;
  }

  @override
  Future<RemoteEntry?> stat(String path) async {
    final normalized = _normalizePath(path);
    if (normalized == '/') {
      return const RemoteEntry('/', size: 0, mtimeSec: 0, isDir: true);
    }
    try {
      final data = await _callApi('/webapi/entry.cgi', {
        'api': 'SYNO.FileStation.List',
        'version': '2',
        'method': 'getinfo',
        'path': jsonEncode([normalized]),
        'additional': '["size","time"]',
      });
      final files =
          ((data['data'] as Map<String, dynamic>?)?['files'] as List?) ??
              const [];
      if (files.isEmpty || files.first is! Map<String, dynamic>) return null;
      return _toEntry(files.first as Map<String, dynamic>);
    } on StorageException catch (e) {
      if (e.code == StorageErrorCode.notFound) return null;
      rethrow;
    }
  }

  @override
  Future<RemoteBody> openRead(
    RemoteEntry file, {
    int? start,
    int? endInclusive,
  }) async {
    for (var attempt = 0; attempt < 2; attempt++) {
      final base = await _ensureBase();
      final sid = await _login(force: attempt > 0);
      final uri = base.replace(
        path: '/webapi/entry.cgi',
        queryParameters: {
          'api': 'SYNO.FileStation.Download',
          'version': '2',
          'method': 'download',
          'path': jsonEncode([_normalizePath(file.locator ?? file.path)]),
          'mode': 'download',
          '_sid': sid,
        },
      );
      final req =
          await _client.getUrl(uri).timeout(const Duration(seconds: 20));
      if (start != null || endInclusive != null) {
        req.headers.set(
          HttpHeaders.rangeHeader,
          'bytes=${start ?? 0}-${endInclusive ?? ''}',
        );
      }
      final res = await req.close().timeout(const Duration(seconds: 20));
      if (res.statusCode == 401 || res.statusCode == 403) {
        await res.drain<void>();
        _sid = null;
        if (attempt == 0) continue;
        throw StorageException(
          StorageErrorCode.authRequired,
          yxTr('群晖登录已失效，请重新连接'),
        );
      }
      if (res.statusCode == 404) {
        await res.drain<void>();
        throw StorageException(
          StorageErrorCode.notFound,
          yxTr('找不到群晖上的音频文件'),
        );
      }
      if (res.statusCode != HttpStatus.ok &&
          res.statusCode != HttpStatus.partialContent) {
        await res.drain<void>();
        throw StorageException(
          StorageErrorCode.protocol,
          yxTr('读取群晖音频失败（HTTP {code}）', {'code': res.statusCode}),
        );
      }
      final ct = res.headers.contentType?.mimeType;
      return RemoteBody(
        res,
        totalLength: file.size,
        contentLength: res.contentLength >= 0 ? res.contentLength : null,
        contentType: ct,
      );
    }
    throw StateError('unreachable');
  }

  @override
  Future<void> writeFile(String path, Uint8List data) async =>
      throw writeBlocked!;

  @override
  Future<void> delete(String path) async => throw writeBlocked!;

  @override
  Future<void> mkdirs(String dir) async => throw writeBlocked!;

  static RemoteEntry _toEntry(
    Map<String, dynamic> item, {
    bool forceDir = false,
  }) {
    final absPath = _normalizePath(item['path'] as String? ?? '/');
    // RemoteScanner 按「无前导斜杠」的相对路径做前缀裁剪，locator 保留群晖绝对路径。
    final entryPath = absPath == '/' ? '' : absPath.substring(1);
    final name = (item['name'] as String?)?.trim();
    final isDir = forceDir || item['isdir'] == true;
    final additional = item['additional'] as Map<String, dynamic>? ?? const {};
    final size = (additional['size'] as num?)?.toInt() ?? 0;
    final time = additional['time'] as Map<String, dynamic>? ?? const {};
    final mtime = (time['mtime'] as num?)?.toInt() ?? 0;
    return RemoteEntry(
      entryPath,
      size: isDir ? 0 : size,
      mtimeSec: mtime,
      isDir: isDir,
      label: (name == null || name.isEmpty) ? null : name,
      locator: absPath,
    );
  }
}

class _SynoSessionExpired implements Exception {
  const _SynoSessionExpired();
}
