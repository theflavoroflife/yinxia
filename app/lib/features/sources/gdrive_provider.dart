// design.md §19.5.2：Drive v3 目录分页和按文件 ID 流式读取。
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'http_factory.dart';
import 'rate_limiter.dart';
import 'storage_provider.dart';

/// 从用户粘贴的 Drive 文件夹链接提取 ID。实际请求始终发给 Drive API。
String googleDriveFolderId(String input) {
  final value = input.trim();
  final uri = Uri.tryParse(value);
  final parts = uri?.pathSegments ?? const <String>[];
  final folder = parts.indexOf('folders');
  if (uri?.scheme == 'https' &&
      uri?.host == 'drive.google.com' &&
      uri!.userInfo.isEmpty &&
      folder >= 0 &&
      folder + 1 < parts.length) {
    final id = parts[folder + 1];
    if (GoogleDriveProvider._id.hasMatch(id) && id != 'root') return id;
  }
  throw const FormatException('请粘贴 Google Drive 网页中该文件夹的链接');
}

class GoogleDriveProvider extends StorageProvider {
  GoogleDriveProvider(this._token, {HttpClient? client, Uri? endpoint})
      : _client = client ??
            storageHttpClient(findProxy: HttpClient.findProxyFromEnvironment),
        _endpoint = endpoint ?? Uri.https('www.googleapis.com', '/drive/v3');

  final Future<String> Function({required bool forceRefresh}) _token;
  final HttpClient _client;
  final Uri _endpoint;
  final _limiter = StorageRateLimiter(8);
  static const _timeout = Duration(seconds: 20);
  static const _folder = 'application/vnd.google-apps.folder';
  static const _fields = 'id,name,mimeType,size,modifiedTime,trashed';
  static final _id = RegExp(r'^[A-Za-z0-9_-]+$');

  @override
  String get kind => 'gdrive';

  @override
  StorageCaps get caps => const StorageCaps(
      canWrite: false, rangeRead: true, maxConcurrent: 4, requestsPerSec: 8);

  @override
  Future<void> ensureAuthorized() async => _token(forceRefresh: false);

  Future<({String email, String name})> account() async {
    final json =
        await _json('about', {'fields': 'user(emailAddress,displayName)'});
    final user = json['user'];
    final email = user is Map ? user['emailAddress'] : null;
    if (email is! String || email.isEmpty) {
      throw const StorageException(
          StorageErrorCode.protocol, 'Google Drive 未返回账号邮箱');
    }
    final name = user is Map ? user['displayName'] : null;
    return (
      email: email.toLowerCase(),
      name: name is String && name.isNotEmpty ? name : email
    );
  }

  Future<RemoteEntry> folder(String id) async {
    const fields = '$_fields,shortcutDetails(targetId,targetMimeType)';
    final item = await _json('files/${_checkId(id)}', {
      'fields': fields,
      'supportsAllDrives': 'true',
    });
    if (item['mimeType'] != _folder || item['trashed'] == true) {
      final shortcut = item['shortcutDetails'];
      final target = shortcut is Map && shortcut['targetMimeType'] == _folder
          ? shortcut['targetId']
          : null;
      if (item['trashed'] != true && target is String && target != id) {
        final actual = await _json('files/${_checkId(target)}', {
          'fields': _fields,
          'supportsAllDrives': 'true',
        });
        if (actual['mimeType'] == _folder && actual['trashed'] != true) {
          return _entry(actual, actual['name'] as String);
        }
      }
      throw const StorageException(
          StorageErrorCode.notFound, '该链接没有指向可访问的 Google Drive 文件夹');
    }
    return _entry(item, item['name'] as String);
  }

  @override
  Future<List<RemoteEntry>> list(String dir, {String? dirLocator}) async {
    final id =
        dirLocator ?? (dir.isEmpty ? 'root' : (await stat(dir))?.locator);
    if (id == null) return [];
    final files = <Map<String, dynamic>>[];
    final tokens = <String>{};
    String? page;
    do {
      final data = await _json('files', {
        'q': "'${_checkId(id)}' in parents and trashed=false",
        'spaces': 'drive',
        'supportsAllDrives': 'true',
        'includeItemsFromAllDrives': 'true',
        'fields': 'nextPageToken,incompleteSearch,files($_fields)',
        'pageSize': '1000',
        if (page != null) 'pageToken': page,
      });
      if (data['incompleteSearch'] == true || data['files'] is! List) {
        throw const StorageException(
            StorageErrorCode.protocol, 'Google Drive 目录返回不完整');
      }
      for (final file in (data['files'] as List).cast<Map<String, dynamic>>()) {
        final mime = file['mimeType'] as String;
        if (mime == _folder ||
            !mime.startsWith('application/vnd.google-apps.')) {
          files.add(file);
        }
      }
      page = data['nextPageToken'] as String?;
      if (page != null && !tokens.add(page)) {
        throw const StorageException(
            StorageErrorCode.protocol, 'Google Drive 目录分页重复');
      }
    } while (page != null);
    final names = <String, int>{};
    for (final file in files) {
      names.update(file['name'] as String, (count) => count + 1,
          ifAbsent: () => 1);
    }
    return [
      for (final file in files)
        _entry(
            file,
            '${dir.isEmpty ? '' : '$dir/'}'
            '${_segment(file, duplicate: names[file['name']]! > 1)}'),
    ];
  }

  static String _segment(Map<String, dynamic> file, {required bool duplicate}) {
    final name = (file['name'] as String)
        .replaceAll('%', '%25')
        .replaceAll('/', '%2F')
        .replaceAll(r'\', '%5C')
        .replaceAll(':', '%3A')
        .replaceAll(RegExp(r'[\x00-\x1F]'), '_');
    final safe =
        name == '.' || name == '..' || name.isEmpty ? '%00$name' : name;
    if (!duplicate) return safe;
    final suffix = '%ID-${file['id']}';
    final dot = file['mimeType'] == _folder ? -1 : safe.lastIndexOf('.');
    return dot > 0
        ? '${safe.substring(0, dot)}$suffix${safe.substring(dot)}'
        : '$safe$suffix';
  }

  static RemoteEntry _entry(Map<String, dynamic> file, String path) =>
      RemoteEntry(path,
          label: file['name'] as String,
          locator: _checkId(file['id'] as String),
          isDir: file['mimeType'] == _folder,
          size: int.tryParse(file['size']?.toString() ?? '') ?? 0,
          mtimeSec: (DateTime.tryParse(file['modifiedTime'] as String? ?? '')
                      ?.millisecondsSinceEpoch ??
                  0) ~/
              1000);

  @override
  Future<RemoteEntry?> stat(String path) async {
    if (path.isEmpty) return folder('root');
    final parts = path.split('/');
    var dir = parts.first;
    if (parts.length == 1) return folder(dir);
    var id = dir;
    RemoteEntry? entry;
    for (var i = 1; i < parts.length; i++) {
      final items = await list(dir, dirLocator: id);
      dir = '$dir/${parts[i]}';
      entry = items.where((item) => item.path == dir).firstOrNull;
      if (entry == null || (i < parts.length - 1 && !entry.isDir)) return null;
      id = entry.locator!;
    }
    return entry;
  }

  @override
  Future<RemoteBody> openRead(RemoteEntry file,
      {int? start, int? endInclusive}) async {
    final id = file.locator ?? (await stat(file.path))?.locator;
    if (id == null) {
      throw const StorageException(
          StorageErrorCode.notFound, '找不到 Google Drive 文件');
    }
    final range = start != null || endInclusive != null;
    final response = await _get(
        'files/${_checkId(id)}', {'alt': 'media', 'supportsAllDrives': 'true'},
        range: range ? 'bytes=${start ?? 0}-${endInclusive ?? ''}' : null);
    final first = start ?? 0;
    final last = endInclusive ?? file.size - 1;
    final expected = range ? last - first + 1 : file.size;
    if ((range &&
            (response.statusCode != 206 ||
                response.headers.value(HttpHeaders.contentRangeHeader) !=
                    'bytes $first-$last/${file.size}')) ||
        (!range && response.statusCode != 200) ||
        (response.contentLength >= 0 && response.contentLength != expected)) {
      await response.listen(null).cancel();
      throw const StorageException(
          StorageErrorCode.protocol, 'Google Drive 返回的音频区间与曲库不符，请重扫');
    }
    return RemoteBody(response.timeout(_timeout),
        totalLength: file.size,
        contentLength: expected,
        contentType: response.headers.contentType?.mimeType);
  }

  Future<Map<String, dynamic>> _json(
      String path, Map<String, String> query) async {
    final response = await _get(path, query);
    final body =
        await response.timeout(_timeout).transform(utf8.decoder).join();
    return jsonDecode(body) as Map<String, dynamic>;
  }

  Future<HttpClientResponse> _get(String path, Map<String, String> query,
          {String? range}) =>
      _limiter.run(() async {
        final uri = _endpoint.replace(
            path: '${_endpoint.path}/$path', queryParameters: query);
        try {
          for (final refresh in [false, true]) {
            final token = await _token(forceRefresh: refresh);
            final request = await _client.getUrl(uri).timeout(_timeout);
            request.followRedirects = false;
            request.headers
                .set(HttpHeaders.authorizationHeader, 'Bearer $token');
            request.headers.set(HttpHeaders.acceptEncodingHeader, 'identity');
            if (range != null) {
              request.headers.set(HttpHeaders.rangeHeader, range);
            }
            final response =
                await request.close().timeout(_timeout, onTimeout: () {
              request.abort();
              throw const StorageException(
                  StorageErrorCode.offline, '连接 Google Drive 超时');
            });
            final status = response.statusCode;
            if (status == 200 || status == 206) return response;
            await response.listen(null).cancel();
            if (status == 401 && !refresh) continue;
            throw StorageException(
                switch (status) {
                  401 => StorageErrorCode.authRequired,
                  404 => StorageErrorCode.notFound,
                  429 => StorageErrorCode.rateLimited,
                  >= 500 => StorageErrorCode.offline,
                  _ => StorageErrorCode.protocol,
                },
                'Google Drive 请求失败（HTTP $status）');
          }
          throw StateError('Google Drive 请求未完成');
        } on SocketException {
          throw const StorageException(
              StorageErrorCode.offline, '无法连接 Google Drive');
        } on HandshakeException {
          throw const StorageException(
              StorageErrorCode.offline, '无法验证 Google Drive 的 HTTPS 连接');
        } on HttpException {
          throw const StorageException(
              StorageErrorCode.protocol, 'Google Drive 的 HTTP 连接中断');
        }
      });

  static String _checkId(String id) {
    if (!_id.hasMatch(id)) {
      throw const StorageException(
          StorageErrorCode.protocol, 'Google Drive 文件 ID 无效');
    }
    return id;
  }

  @override
  Future<void> writeFile(String path, Uint8List data) async => _readOnly();
  @override
  Future<void> delete(String path) async => _readOnly();
  @override
  Future<void> mkdirs(String dir) async => _readOnly();
  Never _readOnly() => throw const StorageException(
      StorageErrorCode.unsupported, 'Google Drive 音乐源为只读');
  @override
  void close() => _client.close(force: true);
}
