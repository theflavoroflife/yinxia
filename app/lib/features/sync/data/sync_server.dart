// yinxiad 的 HTTP 契约（design.md §6.7 / §17.2）。局域网 + Bearer token；
// `https://` 时靠**证书指纹固定**（requirements §8.6）而不是系统信任链——NAS 上
// 是自签证书，没有域名可验证。
//
// 四条路由，和 server/src 的实现一一对应：
//   GET  /api/v1/health                 存活探测（响应带 fingerprint）
//   POST /api/v1/pair/confirm           {code, deviceName} → {token, fingerprint}
//   GET  /api/v1/sync/pull?cursor&limit → {changes, nextSeq, latestSeq}
//   POST /api/v1/sync/push              {changes} → SyncApplyReport 的形状
//
// 指纹：对证书 DER 算 SHA-256，冒号分隔的大写十六进制（和 yinxiad 终端打出来的、
// `openssl x509 -fingerprint -sha256` 一个格式）。配对时第一次连接接受任意证书
// （TOFU），把看到的那张记进 config `sync.fingerprint`；之后每次握手都比对，
// 不对就拒绝——服务器换了证书（重装、数据目录丢了）得解除配对重新配。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart' as crypto;

import '../../../core/models/sync.dart';

/// 服务器拒绝 / 连不上。[code] 是 HTTP 状态码（0 = 网络层 / TLS 没通）。
class SyncServerException implements Exception {
  const SyncServerException(this.message, {this.code = 0});
  final String message;
  final int code;

  @override
  String toString() => 'SyncServerException($code): $message';
}

class PairingResult {
  const PairingResult({required this.token, this.fingerprint = ''});

  final String token;

  /// 配对时看到的服务器证书指纹（明文 HTTP 时是空串）。
  final String fingerprint;
}

/// 把证书 DER 的 SHA-256 排成冒号分隔的大写十六进制。
String formatFingerprint(List<int> der) {
  final digest = crypto.sha256.convert(der).bytes;
  final sb = StringBuffer();
  for (var i = 0; i < digest.length; i++) {
    if (i > 0) sb.write(':');
    sb.write(digest[i].toRadixString(16).toUpperCase().padLeft(2, '0'));
  }
  return sb.toString();
}

/// 指纹比对用的归一化：大写、去掉冒号和空白。空串 = 没配。
String normalizeFingerprint(String fp) =>
    fp.toUpperCase().replaceAll(RegExp(r'[\s:]'), '');

abstract class SyncServer {
  /// 连得上、是 yinxiad 就返回；否则抛 [SyncServerException]。
  Future<void> checkHealth();

  Future<PairingResult> pair(String code, String deviceName);

  Future<SyncChanges> pull(int cursor,
      {int limit = SyncApplyReport.kPullLimit, String? excludeDevice});

  Future<SyncApplyReport> push(List<Map<String, dynamic>> changes);

  /// L2（requirements §8.4）：服务器曲库的一页曲目（`GET /api/v1/tracks`，
  /// 形状同核心 `library.tracks.query`：`{total, items:[Track]}`）。
  Future<({int total, List<Map<String, dynamic>> items})> listTracks(
      {int offset = 0, int limit = 200});

  /// 服务器上某首曲子的原始文件地址（`GET /api/v1/tracks/:id/stream`，支持
  /// Range）。只拼地址，不发请求。
  String trackStreamUrl(String serverTrackId);

  /// L2 下载要带的鉴权头（`{Authorization: Bearer …}`）；下载队列存的是这个。
  Map<String, String> get authHeaders;
}

class HttpSyncServer implements SyncServer {
  /// [pinnedFingerprint]：`https://` 时只接受这张证书（空 = 不固定，走系统信任链）。
  /// [acceptAnyCertificate]：配对时用——自签证书过不了信任链，第一次先收下，
  /// 指纹从 [lastSeenFingerprint] / 配对响应里拿。**只给配对那一次用**，别拿它
  /// 建长驻的客户端。
  HttpSyncServer({
    required this.baseUrl,
    this.token = '',
    String pinnedFingerprint = '',
    bool acceptAnyCertificate = false,
    HttpClient? client,
  }) : _client = client ?? HttpClient() {
    if (Uri.tryParse(baseUrl)?.scheme == 'https') {
      final pinned = normalizeFingerprint(pinnedFingerprint);
      _client.badCertificateCallback = (cert, host, port) {
        lastSeenFingerprint = formatFingerprint(cert.der);
        if (acceptAnyCertificate) return true;
        if (pinned.isEmpty) return false; // 没固定过：维持系统信任链的结论（拒绝）
        final ok = normalizeFingerprint(lastSeenFingerprint) == pinned;
        if (!ok) _lastPinMismatch = true;
        return ok;
      };
    }
  }

  /// 形如 `http://nas:8720` 或 `https://nas:8720`，末尾的 `/` 可有可无。
  final String baseUrl;

  /// 配对时拿到的设备 token；空 = 还没配对。
  final String token;

  final HttpClient _client;

  void close() => _client.close(force: true);

  /// 最近一次握手里看到的证书指纹（配对时据此固定）。
  String lastSeenFingerprint = '';

  bool _lastPinMismatch = false;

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
    } on HandshakeException catch (e) {
      if (_lastPinMismatch) {
        _lastPinMismatch = false;
        throw const SyncServerException(
          '服务器证书和配对时固定的指纹不一致（NAS 重装或数据目录丢了？）。'
          '解除配对后重新配对。',
          code: 0,
        );
      }
      throw SyncServerException('TLS 握手失败：${e.message}', code: 0);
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
    final HttpClientResponse res;
    final String text;
    try {
      res = await req.close().timeout(const Duration(seconds: 30));
      text = await res
          .transform(utf8.decoder)
          .timeout(const Duration(seconds: 30))
          .join();
    } on SocketException catch (e) {
      throw SyncServerException('连接中断：${e.message}', code: 0);
    } on HttpException catch (e) {
      throw SyncServerException('连接中断：${e.message}', code: 0);
    } on TimeoutException {
      req.abort();
      throw const SyncServerException('服务器没有响应', code: 0);
    } on FormatException {
      throw const SyncServerException('服务器返回的文本编码无效。');
    }
    Map<String, dynamic>? parsed;
    if (text.isNotEmpty) {
      try {
        final decoded = jsonDecode(text);
        if (decoded is Map<String, dynamic>) parsed = decoded;
      } on FormatException {
        // 非 JSON（比如端口上跑着别的服务）：按状态码报。
      }
    }
    if (res.statusCode >= 300) {
      final error = parsed?['error'];
      throw SyncServerException(
        error is String ? error : '服务器返回 ${res.statusCode}',
        code: res.statusCode,
      );
    }
    if (parsed == null) {
      throw const SyncServerException('服务器返回的同步响应不是 JSON 对象。');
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
    // 服务器报的指纹要和我们握手里看到的对得上——对不上说明中间有人。
    final claimed = normalizeFingerprint(j['fingerprint'] as String? ?? '');
    final seen = normalizeFingerprint(lastSeenFingerprint);
    if (claimed.isNotEmpty && seen.isNotEmpty && claimed != seen) {
      throw const SyncServerException('服务器声称的证书指纹和它实际用的不一致，拒绝继续。', code: 0);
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
    // 优先信握手里看到的那张；明文 HTTP 两边都是空串。
    var fp = lastSeenFingerprint;
    final claimed = j['fingerprint'];
    if (fp.isEmpty && claimed is String) fp = claimed;
    return PairingResult(token: token, fingerprint: fp);
  }

  @override
  Future<SyncChanges> pull(int cursor,
      {int limit = SyncApplyReport.kPullLimit, String? excludeDevice}) async {
    final json = await _request(
      'GET',
      _uri('/api/v1/sync/pull', {
        'cursor': '$cursor',
        'limit': '$limit',
        if (excludeDevice != null) 'excludeDevice': excludeDevice,
      }),
    );
    final changes = json['changes'];
    if (changes is! List ||
        changes.any((entry) => entry is! Map<String, dynamic>) ||
        !_nonNegativeInt(json['nextSeq']) ||
        !_nonNegativeInt(json['latestSeq'])) {
      throw const SyncServerException('服务器返回的同步页格式无效。');
    }
    return SyncChanges.fromJson(json);
  }

  @override
  Future<SyncApplyReport> push(List<Map<String, dynamic>> changes) async {
    final json = await _request(
      'POST',
      _uri('/api/v1/sync/push'),
      body: {'changes': changes},
    );
    const counters = ['applied', 'stale', 'duplicate', 'unresolved', 'failed'];
    if (counters.any((key) => !_nonNegativeInt(json[key]))) {
      throw const SyncServerException('服务器返回的同步确认格式无效。');
    }
    return SyncApplyReport.fromJson(json);
  }

  bool _nonNegativeInt(Object? value) => value is int && value >= 0;

  @override
  Future<({int total, List<Map<String, dynamic>> items})> listTracks(
      {int offset = 0, int limit = 200}) async {
    final j = await _request(
      'GET',
      _uri('/api/v1/tracks', {'offset': '$offset', 'limit': '$limit'}),
    );
    return (
      total: j['total'] as int? ?? 0,
      items: <Map<String, dynamic>>[
        for (final e in (j['items'] as List? ?? const []))
          if (e is Map<String, dynamic>) e,
      ],
    );
  }

  @override
  Map<String, String> get authHeaders =>
      token.isEmpty ? const {} : {'Authorization': 'Bearer $token'};

  @override
  String trackStreamUrl(String serverTrackId) =>
      _uri('/api/v1/tracks/${Uri.encodeComponent(serverTrackId)}/stream')
          .toString();
}
