// design.md §19.5.1：RFC 4918 的逐层目录读写与 HTTP 区间读取。
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:xml/xml.dart';
import 'package:yinxia/l10n/yx_l10n.dart';

import 'http_factory.dart';
import 'rate_limiter.dart';
import 'root_uri.dart';
import 'storage_provider.dart';

const _propfind = '''<?xml version="1.0" encoding="UTF-8"?>
<d:propfind xmlns:d="DAV:"><d:prop><d:resourcetype/><d:getcontentlength/>
<d:getlastmodified/><d:getetag/></d:prop></d:propfind>''';
const _timeout = Duration(seconds: 30);

class WebDavProvider extends StorageProvider {
  WebDavProvider({
    required this.base,
    required this.username,
    required String password,
    required bool allowCleartext,
    HttpClient? client,
    double? requestsPerSec,
  })  : _password = password,
        _client = client ?? storageHttpClient(),
        _rate = requestsPerSec ?? (base.host == 'dav.jianguoyun.com' ? 2 : 8) {
    if (base.scheme == 'http' && !allowCleartext) {
      _client.close(force: true);
      throw StorageException(
          StorageErrorCode.unsupported, yxTr('需要确认使用明文 HTTP'));
    }
  }

  final Uri base;
  final String username;
  final String _password;
  final HttpClient _client;
  final double _rate;
  late final _limiter = StorageRateLimiter(_rate);
  String? _challenge;
  int _nonceCount = 0;
  bool _rangeRead = true;

  @override
  String get kind => 'webdav';
  @override
  StorageCaps get caps => StorageCaps(
      canWrite: true,
      rangeRead: _rangeRead,
      maxConcurrent: 4,
      requestsPerSec: _rate);
  @override
  void close() => _client.close(force: true);

  Future<HttpClientResponse> _send(
    String method,
    Uri uri, {
    Map<String, String> headers = const {},
    List<int>? bytes,
    required Set<int> accept,
  }) =>
      _limiter.run(() async {
        try {
          for (var attempt = 0; attempt <= 1; attempt++) {
            final req = await _client.openUrl(method, uri).timeout(_timeout);
            req.followRedirects = false;
            req.headers.set(HttpHeaders.acceptEncodingHeader, 'identity');
            headers.forEach(req.headers.set);
            final challenge = _challenge;
            if (challenge != null && username.isNotEmpty) {
              req.headers.set(HttpHeaders.authorizationHeader,
                  _authorization(challenge, method, uri));
            }
            if (bytes != null) {
              req.contentLength = bytes.length;
              req.add(bytes);
            }
            final res = await req.close().timeout(_timeout, onTimeout: () {
              req.abort();
              throw TimeoutException('WebDAV 请求超时');
            });
            if (accept.contains(res.statusCode)) return res;
            final challenges =
                res.headers[HttpHeaders.wwwAuthenticateHeader] ?? const [];
            final retry = res.headers.value(HttpHeaders.retryAfterHeader);
            await _discard(res);
            if (res.statusCode == 401 && attempt == 0 && username.isNotEmpty) {
              final picked = challenges
                      .where((v) => v.toLowerCase().startsWith('digest '))
                      .firstOrNull ??
                  challenges
                      .where((v) => v.toLowerCase().startsWith('basic'))
                      .firstOrNull;
              if (picked != null) {
                _challenge = picked;
                _nonceCount = 0;
                continue;
              }
            }
            throw StorageException(
                switch (res.statusCode) {
                  401 || 403 => StorageErrorCode.authRequired,
                  404 => StorageErrorCode.notFound,
                  429 => StorageErrorCode.rateLimited,
                  507 => StorageErrorCode.quota,
                  409 || 412 || 416 => StorageErrorCode.conflict,
                  >= 500 => StorageErrorCode.offline,
                  _ => StorageErrorCode.protocol,
                },
                yxTr('WebDAV 请求失败（HTTP {status}）', {'status': res.statusCode}),
                retryAfter: _retryAfter(retry));
          }
          throw StorageException(
              StorageErrorCode.authRequired, yxTr('WebDAV 认证失败'));
        } on TimeoutException {
          throw StorageException(StorageErrorCode.offline, yxTr('WebDAV 连接超时'));
        } on SocketException {
          throw StorageException(
              StorageErrorCode.offline, yxTr('无法连接到 WebDAV'));
        } on HandshakeException {
          throw StorageException(
              StorageErrorCode.authRequired, yxTr('WebDAV TLS 证书校验失败'));
        } on HttpException {
          throw StorageException(
              StorageErrorCode.offline, yxTr('WebDAV 连接已中断'));
        }
      });

  static Duration? _retryAfter(String? raw) {
    if (raw == null) return null;
    var seconds = int.tryParse(raw);
    if (seconds == null) {
      try {
        seconds = HttpDate.parse(raw).difference(DateTime.now()).inSeconds;
      } on HttpException {
        return null;
      } on FormatException {
        return null;
      }
    }
    return Duration(seconds: max(0, seconds));
  }

  static Future<void> _discard(HttpClientResponse res) async {
    await res.timeout(_timeout).drain<void>();
  }

  String _authorization(String challenge, String method, Uri uri) {
    if (challenge.toLowerCase().startsWith('basic')) {
      return 'Basic ${base64Encode(utf8.encode('$username:$_password'))}';
    }
    final fields = <String, String>{};
    for (final match
        in RegExp(r'([\w-]+)\s*=\s*(?:"((?:[^"\\]|\\.)*)"|([^,\s]+))')
            .allMatches(challenge.substring(7))) {
      fields[match[1]!.toLowerCase()] =
          match[2]?.replaceAllMapped(RegExp(r'\\(.)'), (m) => m[1]!) ??
              match[3]!;
    }
    final realm = fields['realm'];
    final nonce = fields['nonce'];
    final algorithm = fields['algorithm'] ?? 'MD5';
    final upper = algorithm.toUpperCase();
    final hash = switch (upper) {
      'MD5' || 'MD5-SESS' => md5,
      'SHA-256' || 'SHA-256-SESS' => sha256,
      _ => null,
    };
    final qop = fields['qop'];
    if (hash == null ||
        realm == null ||
        nonce == null ||
        (qop != null &&
            !qop.split(',').map((s) => s.trim()).contains('auth'))) {
      throw StorageException(
          StorageErrorCode.unsupported, yxTr('不支持服务器提供的 Digest 认证方式'));
    }
    final target = uri.path;
    final cnonce = randomHex(8);
    final nc = (++_nonceCount).toRadixString(16).padLeft(8, '0');
    String h(String s) => hash.convert(utf8.encode(s)).toString();
    String quote(String s) =>
        '"${s.replaceAll(r'\', r'\\').replaceAll('"', r'\"')}"';
    var a1 = h('$username:$realm:$_password');
    if (upper.endsWith('-SESS')) a1 = h('$a1:$nonce:$cnonce');
    final a2 = h('$method:$target');
    final digest = qop == null
        ? h('$a1:$nonce:$a2')
        : h('$a1:$nonce:$nc:$cnonce:auth:$a2');
    return 'Digest ${[
      'username=${quote(username)}',
      'realm=${quote(realm)}',
      'nonce=${quote(nonce)}',
      'uri=${quote(target)}',
      'response=${quote(digest)}',
      'algorithm=$algorithm',
      if (fields['opaque'] case final opaque?) 'opaque=${quote(opaque)}',
      if (qop != null) ...['qop=auth', 'nc=$nc'],
      if (qop != null || upper.endsWith('-SESS')) 'cnonce=${quote(cnonce)}',
    ].join(', ')}';
  }

  @override
  Future<void> ensureAuthorized() async {
    final entry = await stat('');
    if (entry == null || !entry.isDir) {
      throw StorageException(
          StorageErrorCode.notFound, yxTr('WebDAV 地址没有指向目录'));
    }
  }

  @override
  Future<List<RemoteEntry>> list(String dir, {String? dirLocator}) =>
      _properties(dir, depth: 1, directory: true);

  @override
  Future<RemoteEntry?> stat(String path) async {
    try {
      final entries =
          await _properties(path, depth: 0, directory: path.isEmpty);
      return entries.firstOrNull;
    } on StorageException catch (error) {
      if (error.code == StorageErrorCode.notFound) return null;
      rethrow;
    }
  }

  Future<List<RemoteEntry>> _properties(
    String path, {
    required int depth,
    required bool directory,
  }) async {
    final uri = webDavUrl(base, path, directory: directory);
    final res = await _send('PROPFIND', uri,
        accept: {207},
        headers: {
          'Depth': '$depth',
          'Content-Type': 'application/xml; charset=utf-8'
        },
        bytes: utf8.encode(_propfind));
    final bytes = BytesBuilder(copy: false);
    await for (final chunk in res.timeout(_timeout)) {
      bytes.add(chunk);
      if (bytes.length > 8 * 1024 * 1024) {
        throw StorageException(
            StorageErrorCode.protocol, yxTr('WebDAV 目录响应过大'));
      }
    }
    try {
      return _parseProperties(utf8.decode(bytes.takeBytes()), uri, path, depth);
    } on FormatException {
      throw StorageException(
          StorageErrorCode.protocol, yxTr('WebDAV 目录响应格式无效'));
    } on XmlException {
      throw StorageException(
          StorageErrorCode.protocol, yxTr('WebDAV 目录响应 XML 无效'));
    }
  }

  List<RemoteEntry> _parseProperties(
      String xml, Uri uri, String path, int depth) {
    final root = XmlDocument.parse(xml).rootElement;
    if (root.name.local != 'multistatus' || root.namespaceUri != 'DAV:') {
      throw const FormatException('无效的 WebDAV multistatus');
    }
    final baseParts =
        base.pathSegments.where((part) => part.isNotEmpty).toList();
    final expected = remoteSegments(path);
    final entries = <String, RemoteEntry>{};
    var sawDirectory = false;
    for (final response in root.findElements('response', namespace: 'DAV:')) {
      final href = response.getElement('href', namespace: 'DAV:')?.innerText;
      if (href == null) throw const FormatException('缺少 href');
      final address = uri.resolve(href.trim());
      if (address.origin != base.origin || address.userInfo.isNotEmpty) {
        continue;
      }
      final parts = address.pathSegments.toList();
      if (parts.isNotEmpty && parts.last.isEmpty) parts.removeLast();
      if (parts.any((p) => p.contains('/')) || !_startsWith(parts, baseParts)) {
        continue;
      }
      final relative = parts.sublist(baseParts.length);
      final self =
          relative.length == expected.length && _startsWith(relative, expected);
      if (depth == 0
          ? !self
          : !self &&
              (relative.length != expected.length + 1 ||
                  !_startsWith(relative, expected))) {
        continue;
      }
      final remotePath = relative.join('/');
      remoteSegments(remotePath);
      final properties = <String, XmlElement>{};
      for (final propstat
          in response.findElements('propstat', namespace: 'DAV:')) {
        final status =
            propstat.getElement('status', namespace: 'DAV:')?.innerText;
        if (status == null ||
            !RegExp(r'^HTTP/\S+ 2\d\d(?:\s|$)').hasMatch(status.trim())) {
          continue;
        }
        final prop = propstat.getElement('prop', namespace: 'DAV:');
        for (final node in prop?.childElements ?? const <XmlElement>[]) {
          if (node.namespaceUri == 'DAV:') properties[node.name.local] = node;
        }
      }
      final type = properties['resourcetype'];
      if (type == null) {
        throw StorageException(
            StorageErrorCode.protocol, yxTr('WebDAV 返回了无法读取的文件属性'));
      }
      final isDir = type.getElement('collection', namespace: 'DAV:') != null;
      if (self && depth == 1) {
        sawDirectory = isDir;
        continue;
      }
      final size = isDir
          ? 0
          : int.tryParse(
              properties['getcontentlength']?.innerText.trim() ?? '');
      if (size == null || size < 0) throw const FormatException('文件大小缺失');
      var mtime = 0;
      if (properties['getlastmodified'] case final date?) {
        mtime = HttpDate.parse(date.innerText.trim()).millisecondsSinceEpoch ~/
            1000;
      }
      entries[remotePath] = RemoteEntry(remotePath,
          size: size,
          mtimeSec: mtime,
          isDir: isDir,
          etag: properties['getetag']?.innerText);
    }
    if (depth == 1 && !sawDirectory) {
      throw StorageException(
          StorageErrorCode.protocol, yxTr('响应没有确认请求的 WebDAV 目录'));
    }
    return entries.values.toList();
  }

  static bool _startsWith(List<String> parts, List<String> prefix) {
    if (prefix.length > parts.length) return false;
    for (var i = 0; i < prefix.length; i++) {
      if (parts[i] != prefix[i]) return false;
    }
    return true;
  }

  @override
  Future<RemoteBody> openRead(RemoteEntry file,
      {int? start, int? endInclusive}) async {
    final begin = start ?? 0;
    final end = endInclusive ?? file.size - 1;
    final range = start != null || endInclusive != null;
    if (range && (begin < 0 || end < begin || end >= file.size)) {
      throw RangeError('无效的 WebDAV Range');
    }
    final res = await _send('GET', webDavUrl(base, file.path),
        accept: {200, if (range) 206},
        headers: {if (range) 'Range': 'bytes=$begin-$end'});
    final type = res.headers.contentType?.mimeType;
    final stream = res.timeout(_timeout);
    if (res.statusCode == 206) {
      final header = res.headers.value(HttpHeaders.contentRangeHeader) ?? '';
      if (header != 'bytes $begin-$end/${file.size}') {
        await _discard(res);
        throw StorageException(
            StorageErrorCode.protocol, yxTr('WebDAV 返回了错误的 Content-Range'));
      }
      return RemoteBody(_slice(stream, 0, end - begin + 1),
          totalLength: file.size,
          contentLength: end - begin + 1,
          contentType: type);
    }
    if (range) {
      _rangeRead = false;
      return RemoteBody(_slice(stream, begin, end - begin + 1),
          totalLength: file.size,
          contentLength: end - begin + 1,
          contentType: type);
    }
    return RemoteBody(stream,
        totalLength: res.contentLength >= 0 ? res.contentLength : null,
        contentLength: res.contentLength >= 0 ? res.contentLength : null,
        contentType: type);
  }

  static Stream<List<int>> _slice(
      Stream<List<int>> stream, int skip, int remain) async* {
    await for (final chunk in stream) {
      if (skip >= chunk.length) {
        skip -= chunk.length;
        continue;
      }
      final count = min(chunk.length - skip, remain);
      yield chunk.sublist(skip, skip + count);
      remain -= count;
      skip = 0;
      if (remain == 0) return;
    }
    if (remain != 0) {
      throw StorageException(
          StorageErrorCode.protocol, yxTr('WebDAV 提前结束了文件响应'));
    }
  }

  @override
  Future<void> writeFile(String path, Uint8List data) async {
    final temporary = '$path.tmp-${randomHex(4)}';
    final tempUri = webDavUrl(base, temporary);
    try {
      await _discard(
          await _send('PUT', tempUri, bytes: data, accept: {200, 201, 204}));
      await _discard(await _send('MOVE', tempUri, accept: {
        201,
        204
      }, headers: {
        'Destination': webDavUrl(base, path).toString(),
        'Overwrite': 'T',
      }));
    } catch (_) {
      try {
        await delete(temporary);
      } on StorageException {/* 保留原错误 */}
      rethrow;
    }
  }

  @override
  Future<void> delete(String path) async {
    if (path.isEmpty) throw ArgumentError('不能删除存储根');
    await _discard(
        await _send('DELETE', webDavUrl(base, path), accept: {200, 204, 404}));
  }

  @override
  Future<void> mkdirs(String dir) async {
    final parts = <String>[];
    for (final part in remoteSegments(dir)) {
      parts.add(part);
      await _discard(await _send(
          'MKCOL', webDavUrl(base, parts.join('/'), directory: true),
          accept: {201, 405}));
    }
  }
}

String randomHex(int bytes) {
  final random = Random.secure();
  return List.generate(
          bytes, (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0'))
      .join();
}
