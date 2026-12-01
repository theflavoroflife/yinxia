// yinxiad 的 HTTP 契约（design.md §6.7 / §17.2）。只做局域网、Bearer token。
//
// 四条路由，和 server/src 的实现一一对应：
//   GET  /api/v1/health                 存活探测
//   POST /api/v1/pair/confirm           {code, deviceName} → {token}
//   GET  /api/v1/sync/pull?cursor&limit → {changes, nextSeq, latestSeq}
//   POST /api/v1/sync/push              {changes} → SyncApplyReport 的形状
//
// TLS + 证书指纹固定（requirements §8.6）还没做：现在 `http://` 直连，`https://`
// 走系统信任链（自签证书会被拒）。做之前要给 pubspec 加 `crypto` 包算指纹，
// 见 docs/handoff.md。
library;

import 'dart:convert';
import 'dart:async';
import 'dart:io';

import '../../../core/models/sync.dart';

/// 服务器拒绝 / 连不上。[code] 是 HTTP 状态码（0 = 网络层没通）。
class SyncServerException implements Exception {
  const SyncServerException(this.message, {this.code = 0});
  final String message;
  final int code;

  @override
  String toString() => 'SyncServerException($code): $message';
}

class PairingResult {
  const PairingResult({required this.token});
  final String token;
}

abstract class SyncServer {
  /// 连得上、是 yinxiad 就返回；否则抛 [SyncServerException]。
  Future<void> checkHealth();

  Future<PairingResult> pair(String code, String deviceName);

  /// [excludeDevice] 非空时服务器跳过该设备的变更（把自己刚推的还回来是白费流量）。
  Future<SyncChanges> pull(int cursor,
      {int limit = SyncApplyReport.kPullLimit, String? excludeDevice});

  Future<SyncApplyReport> push(List<Map<String, dynamic>> changes);
}

class HttpSyncServer implements SyncServer {
  HttpSyncServer({
    required this.baseUrl,
    this.token = '',
    HttpClient? client,
  }) : _client = client ?? HttpClient();

  /// 形如 `http://nas:8720`，末尾的 `/` 可有可无。
  final String baseUrl;

  /// 配对时拿到的设备 token；空 = 还没配对。
  final String token;

  final HttpClient _client;

  Uri _uri(String path, [Map<String, String>? query]) {
    final base = baseUrl.replaceFirst(RegExp(r'/+$'), '');
    return Uri.parse('$base$path').replace(queryParameters: query);
  }

  Future<Map<String, dynamic>> _request(
    String method,
    Uri uri, {
    Object? body,
    bool authenticated = true,
  }) async {
    HttpClientRequest req;
    try {
      req = await _client
          .openUrl(method, uri)
          .timeout(const Duration(seconds: 10));
    } on SocketException catch (e) {
      throw SyncServerException('连不上服务器：${e.message}', code: 0);
    } on TimeoutException {
      throw const SyncServerException('连不上服务器：超时', code: 0);
    }
    req.headers.set(HttpHeaders.acceptHeader, 'application/json');
    if (authenticated && token.isNotEmpty) {
      req.headers.set(HttpHeaders.authorizationHeader, 'Bearer $token');
    }
    if (body != null) {
      req.headers.set(
          HttpHeaders.contentTypeHeader, 'application/json; charset=utf-8');
      req.add(utf8.encode(jsonEncode(body)));
    }
    HttpClientResponse res;
    try {
      res = await req.close().timeout(const Duration(seconds: 30));
    } on SocketException catch (e) {
      throw SyncServerException('连接中断：${e.message}', code: 0);
    } on TimeoutException {
      throw const SyncServerException('服务器没有响应', code: 0);
    }
    final text = await res.transform(utf8.decoder).join();
    Map<String, dynamic> parsed = const {};
    if (text.isNotEmpty) {
      try {
        final decoded = jsonDecode(text);
        if (decoded is Map<String, dynamic>) parsed = decoded;
      } on FormatException {
        // 非 JSON（比如端口上跑着别的服务）：按状态码报。
      }
    }
    if (res.statusCode >= 400) {
      throw SyncServerException(
        parsed['error'] as String? ?? '服务器返回 ${res.statusCode}',
        code: res.statusCode,
      );
    }
    return parsed;
  }

  @override
  Future<void> checkHealth() async {
    final j =
        await _request('GET', _uri('/api/v1/health'), authenticated: false);
    if (j['status'] != 'ok') {
      throw const SyncServerException('这个地址不是音匣同步服务', code: 0);
    }
  }

  @override
  Future<PairingResult> pair(String code, String deviceName) async {
    final j = await _request(
      'POST',
      _uri('/api/v1/pair/confirm'),
      body: {'code': code, 'deviceName': deviceName},
      authenticated: false,
    );
    final token = j['token'];
    if (token is! String || token.isEmpty) {
      throw SyncServerException(j['error'] as String? ?? '配对失败', code: 0);
    }
    return PairingResult(token: token);
  }

  @override
  Future<SyncChanges> pull(int cursor,
          {int limit = SyncApplyReport.kPullLimit,
          String? excludeDevice}) async =>
      SyncChanges.fromJson(await _request(
        'GET',
        _uri('/api/v1/sync/pull', {
          'cursor': '$cursor',
          'limit': '$limit',
          if (excludeDevice != null) 'excludeDevice': excludeDevice,
        }),
      ));

  @override
  Future<SyncApplyReport> push(List<Map<String, dynamic>> changes) async =>
      SyncApplyReport.fromJson(await _request(
        'POST',
        _uri('/api/v1/sync/push'),
        body: {'changes': changes},
      ));
}
