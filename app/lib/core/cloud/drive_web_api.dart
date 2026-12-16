// design.md §24.3：纯 Dart 的 Google Drive v3 API 客户端。
//
// 不碰 dart:io，也不碰 package:web：底层 HTTP 经 [CloudHttpClient] 注入。
// 覆盖两块操作：
//   · `appDataFolder`（`spaces=appDataFolder`）：列目录、读 / 写投递箱文件（library.json、
//     devices/<id>/catalog.yxs、seg-*.yxs、snap-*.yxs、device.yxs）；
//   · 普通 Drive 空间（`spaces=drive`）：按 fileId 下载文本（同目录 `.lrc`）、按根文件夹 id
//     沿相对路径查找同目录的 `.lrc` 文件、以及没有 catalog.yxs 时按文件夹直接列出音频兜底。
library;

import 'dart:convert';
import 'dart:typed_data';

import 'package:yinxia/l10n/yx_l10n.dart';

class CloudHttpResponse {
  const CloudHttpResponse({
    required this.status,
    required this.bodyBytes,
    this.headers = const <String, String>{},
  });

  final int status;
  final Uint8List bodyBytes;
  final Map<String, String> headers;

  String get bodyText => utf8.decode(bodyBytes, allowMalformed: true);
}

/// 极简 HTTP 抽象：浏览器接 `window.fetch`，VM 单测接内存假服务。
abstract class CloudHttpClient {
  Future<CloudHttpResponse> request(
    String method,
    Uri uri, {
    Map<String, String> headers = const <String, String>{},
    Uint8List? bodyBytes,
  });
}

class DriveApiException implements Exception {
  const DriveApiException(this.status, this.message);

  final int status;
  final String message;

  bool get isUnauthorized => status == 401;
  bool get isNotFound => status == 404;

  @override
  String toString() => 'DriveApiException($status): $message';
}

class DriveFileEntry {
  const DriveFileEntry({
    required this.id,
    required this.name,
    required this.mimeType,
    required this.size,
    required this.modifiedTimeMs,
  });

  static const folderMime = 'application/vnd.google-apps.folder';

  final String id;
  final String name;
  final String mimeType;
  final int size;
  final int modifiedTimeMs;

  bool get isFolder => mimeType == folderMime;
}

class DriveWebApi {
  DriveWebApi({
    required CloudHttpClient http,
    required Future<String> Function({bool forceRefresh}) accessToken,
    Uri? endpoint,
    Uri? uploadEndpoint,
  })  : _http = http,
        _accessToken = accessToken,
        _endpoint = endpoint ?? Uri.https('www.googleapis.com', '/drive/v3'),
        _uploadEndpoint = uploadEndpoint ??
            Uri.https('www.googleapis.com', '/upload/drive/v3');

  final CloudHttpClient _http;
  final Future<String> Function({bool forceRefresh}) _accessToken;
  final Uri _endpoint;
  final Uri _uploadEndpoint;

  static const _fields = 'id,name,mimeType,size,modifiedTime,trashed';

  /// `appDataFolder` 下的文件夹 id 缓存：相对 `appDataFolder` 的路径 → Drive fileId。
  final _appDataFolders = <String, String>{};

  /// `drive` 空间里的子文件夹 id 缓存：`<rootFolderId>/<subDir>` → Drive fileId。
  final _driveFolders = <String, String>{};

  /// `drive` 空间里某目录已查过的 `.lrc` 文件清单：`folderId` → `{小写的 .lrc 文件名: fileId}`。
  final _lrcIndex = <String, Map<String, String>>{};

  void clearCache() {
    _appDataFolders.clear();
    _driveFolders.clear();
    _lrcIndex.clear();
  }

  /// 注入上次在浏览器 localStorage 里记下的 appDataFolder 目录 id 映射，省掉刷新后
  /// 逐层查找 `yinxia-sync / v1 / lib-<id> / devices` 的 4 轮串行 RTT。
  void seedAppDataFolderCache(Map<String, String> entries) {
    entries.forEach((k, v) {
      if (k.isNotEmpty && v.isNotEmpty) _appDataFolders[k] = v;
    });
  }

  Map<String, String> exportAppDataFolderCache() =>
      Map<String, String>.unmodifiable(_appDataFolders);

  /// 拆出相对 `appDataFolder` 的路径段（接受带或不带 `appDataFolder/` 前缀）。
  List<String> _appDataParts(String path) {
    final trimmed = path.replaceAll(RegExp(r'^/+|/+$'), '');
    if (trimmed.isEmpty || trimmed == 'appDataFolder') return const [];
    final parts = trimmed.split('/').where((p) => p.isNotEmpty).toList();
    if (parts.isNotEmpty && parts.first == 'appDataFolder') {
      parts.removeAt(0);
    }
    return parts;
  }

  Future<String?> _resolveAppDataFolder(List<String> parts,
      {required bool create}) async {
    if (parts.isEmpty) return 'appDataFolder';
    var parentId = 'appDataFolder';
    final prefix = StringBuffer();
    for (final name in parts) {
      if (prefix.isNotEmpty) prefix.write('/');
      prefix.write(name);
      final key = prefix.toString();
      final cached = _appDataFolders[key];
      if (cached != null) {
        parentId = cached;
        continue;
      }
      final existing = await _findChild(
        parentId,
        name,
        space: 'appDataFolder',
        folderOnly: true,
      );
      if (existing != null) {
        _appDataFolders[key] = existing.id;
        parentId = existing.id;
        continue;
      }
      if (!create) return null;
      final created = await _createAppDataFolder(parentId, name);
      _appDataFolders[key] = created;
      parentId = created;
    }
    return parentId;
  }

  /// 列出 `appDataFolder` 下某个目录的直接子项；目录不存在返回空列表。
  /// 若命中了过期的目录 id 缓存（回 404），清空目录缓存后按路径重查一次。
  Future<List<DriveFileEntry>> listAppDataDir(String dir) async {
    final parts = _appDataParts(dir);
    final folderId = await _resolveAppDataFolder(parts, create: false);
    if (folderId == null) return const [];
    try {
      return await _listChildren(folderId, space: 'appDataFolder');
    } on DriveApiException catch (e) {
      if (!e.isNotFound || _appDataFolders.isEmpty) rethrow;
      _appDataFolders.clear();
      final freshId = await _resolveAppDataFolder(parts, create: false);
      if (freshId == null) return const [];
      return _listChildren(freshId, space: 'appDataFolder');
    }
  }

  /// 删除 `appDataFolder` 下的单个文件（压缩旧分段后清理用）；已不存在（404）视为成功。
  Future<void> deleteFile(String fileId) async {
    final uri = _endpoint.replace(
      path: '${_endpoint.path}/files/${Uri.encodeComponent(fileId)}',
    );
    try {
      await _authorizedRequest('DELETE', uri);
    } on DriveApiException catch (e) {
      if (e.isNotFound) return;
      rethrow;
    }
  }

  /// 读取 `appDataFolder` 下某个文件的字节；文件不存在返回 null。
  Future<Uint8List?> readAppDataBytes(String path) async {
    final parts = _appDataParts(path);
    if (parts.isEmpty) return null;
    final dirId = await _resolveAppDataFolder(
      parts.sublist(0, parts.length - 1),
      create: false,
    );
    if (dirId == null) return null;
    final entry = await _findChild(
      dirId,
      parts.last,
      space: 'appDataFolder',
      folderOnly: false,
    );
    if (entry == null) return null;
    return downloadFileBytes(entry.id);
  }

  Future<String?> readAppDataText(String path) async {
    final bytes = await readAppDataBytes(path);
    return bytes == null ? null : utf8.decode(bytes, allowMalformed: true);
  }

  /// 在 `appDataFolder` 下原子覆盖写一个文件（自动建父目录）。
  Future<void> writeAppDataBytes(String path, Uint8List bytes) async {
    final parts = _appDataParts(path);
    if (parts.isEmpty) {
      throw DriveApiException(400, yxTr('appDataFolder 路径不能为空'));
    }
    final dirId = (await _resolveAppDataFolder(
      parts.sublist(0, parts.length - 1),
      create: true,
    ))!;
    final name = parts.last;
    final existing = await _findChild(
      dirId,
      name,
      space: 'appDataFolder',
      folderOnly: false,
    );
    if (existing != null) {
      final uri = _uploadEndpoint.replace(
        path:
            '${_uploadEndpoint.path}/files/${Uri.encodeComponent(existing.id)}',
        queryParameters: {'uploadType': 'media'},
      );
      await _authorizedRequest(
        'PATCH',
        uri,
        headers: {'content-type': 'application/octet-stream'},
        bodyBytes: bytes,
      );
      return;
    }

    const boundary = 'yinxia_web_upload_boundary_24';
    final meta = jsonEncode({
      'name': name,
      'parents': [dirId]
    });
    final builder = BytesBuilder(copy: false)
      ..add(utf8.encode('--$boundary\r\n'
          'Content-Type: application/json; charset=UTF-8\r\n\r\n'
          '$meta\r\n'
          '--$boundary\r\n'
          'Content-Type: application/octet-stream\r\n\r\n'))
      ..add(bytes)
      ..add(utf8.encode('\r\n--$boundary--\r\n'));

    final uri = _uploadEndpoint.replace(
      path: '${_uploadEndpoint.path}/files',
      queryParameters: {'uploadType': 'multipart'},
    );
    await _authorizedRequest(
      'POST',
      uri,
      headers: {'content-type': 'multipart/related; boundary=$boundary'},
      bodyBytes: builder.takeBytes(),
    );
  }

  /// 列出普通 Drive 空间（`spaces=drive`）下某个文件夹的直接子项（扫描音乐目录用）。
  Future<List<DriveFileEntry>> listDriveDir(String folderId) {
    if (folderId.isEmpty) return Future.value(const []);
    return _listChildren(folderId, space: 'drive');
  }

  /// 按字节区间读取 Drive 文件头部字节（例如拉前 256 KB 解析音频标签与时长）。
  Future<Uint8List> downloadFileRange(
    String fileId, {
    required int start,
    required int end,
  }) async {
    if (start < 0 || end < start) return Uint8List(0);
    final uri = _endpoint.replace(
      path: '${_endpoint.path}/files/${Uri.encodeComponent(fileId)}',
      queryParameters: {'alt': 'media', 'supportsAllDrives': 'true'},
    );
    try {
      final res = await _authorizedRequest(
        'GET',
        uri,
        headers: {'range': 'bytes=$start-$end'},
      );
      return res.bodyBytes;
    } on DriveApiException catch (e) {
      // 空文件或超出末尾（HTTP 416）按空切片返回，不中断扫描。
      if (e.status == 416) return Uint8List(0);
      rethrow;
    }
  }

  /// 按 Drive fileId 下载完整字节（读 `.yxs`、读 `.lrc`、以及无 SW 时的音频兜底）。
  Future<Uint8List> downloadFileBytes(String fileId) async {
    final uri = _endpoint.replace(
      path: '${_endpoint.path}/files/${Uri.encodeComponent(fileId)}',
      queryParameters: {'alt': 'media', 'supportsAllDrives': 'true'},
    );
    final res = await _authorizedRequest('GET', uri);
    return res.bodyBytes;
  }

  /// 查找 Google Drive 音乐文件夹下与某首曲目同目录的同名 `.lrc` 文件文本。
  /// [rootFolderId] 是 `roots.locator`，[trackRelativePath] 是 `tracks.path`（如 `Artist/Album/01.flac`）。
  Future<String?> readSiblingLrc({
    required String rootFolderId,
    required String trackRelativePath,
  }) async {
    if (rootFolderId.isEmpty || trackRelativePath.isEmpty) return null;
    final slash = trackRelativePath.lastIndexOf('/');
    final dirRel = slash > 0 ? trackRelativePath.substring(0, slash) : '';
    final fileName =
        slash >= 0 ? trackRelativePath.substring(slash + 1) : trackRelativePath;
    final dot = fileName.lastIndexOf('.');
    final stem = dot > 0 ? fileName.substring(0, dot) : fileName;
    if (stem.isEmpty) return null;

    var folderId = rootFolderId;
    if (dirRel.isNotEmpty) {
      final resolved = await _resolveDriveSubfolder(rootFolderId, dirRel);
      if (resolved == null) return null;
      folderId = resolved;
    }

    var map = _lrcIndex[folderId];
    if (map == null) {
      final entries = await _listChildren(folderId, space: 'drive');
      map = <String, String>{};
      for (final e in entries) {
        if (!e.isFolder && e.name.toLowerCase().endsWith('.lrc')) {
          map[e.name.toLowerCase()] = e.id;
        }
      }
      _lrcIndex[folderId] = map;
    }
    final lrcId = map['${stem.toLowerCase()}.lrc'];
    if (lrcId == null) return null;
    final bytes = await downloadFileBytes(lrcId);
    return utf8.decode(bytes, allowMalformed: true);
  }

  Future<String?> _resolveDriveSubfolder(
      String rootFolderId, String dirRel) async {
    var parentId = rootFolderId;
    final prefix = StringBuffer(rootFolderId);
    for (final seg in dirRel.split('/').where((s) => s.isNotEmpty)) {
      prefix.write('/$seg');
      final key = prefix.toString();
      final cached = _driveFolders[key];
      if (cached != null) {
        parentId = cached;
        continue;
      }
      final child = await _findChild(
        parentId,
        seg,
        space: 'drive',
        folderOnly: true,
      );
      if (child == null) return null;
      _driveFolders[key] = child.id;
      parentId = child.id;
    }
    return parentId;
  }

  Future<DriveFileEntry?> _findChild(
    String parentId,
    String name, {
    required String space,
    required bool folderOnly,
  }) async {
    final escaped = name.replaceAll(r'\', r'\\').replaceAll("'", r"\'");
    final q = StringBuffer(
        "'$parentId' in parents and trashed=false and name='$escaped'");
    if (folderOnly) {
      q.write(" and mimeType='${DriveFileEntry.folderMime}'");
    }
    final uri = _endpoint.replace(
      path: '${_endpoint.path}/files',
      queryParameters: {
        'q': q.toString(),
        'spaces': space,
        'fields': 'files($_fields)',
        'pageSize': '10',
        if (space == 'drive') 'supportsAllDrives': 'true',
        if (space == 'drive') 'includeItemsFromAllDrives': 'true',
      },
    );
    final res = await _authorizedRequest('GET', uri);
    final decoded = jsonDecode(res.bodyText);
    if (decoded is! Map<String, dynamic>) return null;
    final files = decoded['files'];
    if (files is! List || files.isEmpty) return null;
    // 同名多份（Drive 允许同名）时取最新修改的一份。
    final parsed = [
      for (final f in files)
        if (f is Map<String, dynamic>) _parseEntry(f),
    ]..sort((a, b) => b.modifiedTimeMs.compareTo(a.modifiedTimeMs));
    return parsed.isEmpty ? null : parsed.first;
  }

  Future<List<DriveFileEntry>> _listChildren(
    String folderId, {
    required String space,
  }) async {
    final out = <DriveFileEntry>[];
    String? pageToken;
    do {
      final uri = _endpoint.replace(
        path: '${_endpoint.path}/files',
        queryParameters: {
          'q': "'$folderId' in parents and trashed=false",
          'spaces': space,
          'fields': 'nextPageToken,files($_fields)',
          'pageSize': '1000',
          if (pageToken != null) 'pageToken': pageToken,
          if (space == 'drive') 'supportsAllDrives': 'true',
          if (space == 'drive') 'includeItemsFromAllDrives': 'true',
        },
      );
      final res = await _authorizedRequest('GET', uri);
      final decoded = jsonDecode(res.bodyText);
      if (decoded is! Map<String, dynamic>) break;
      final files = decoded['files'];
      if (files is List) {
        for (final f in files) {
          if (f is Map<String, dynamic>) out.add(_parseEntry(f));
        }
      }
      final next = decoded['nextPageToken'];
      pageToken = next is String && next.isNotEmpty ? next : null;
    } while (pageToken != null);
    return out;
  }

  Future<String> _createAppDataFolder(String parentId, String name) async {
    final uri = _endpoint.replace(
      path: '${_endpoint.path}/files',
      queryParameters: {'fields': 'id'},
    );
    final res = await _authorizedRequest(
      'POST',
      uri,
      headers: {'content-type': 'application/json; charset=UTF-8'},
      bodyBytes: Uint8List.fromList(utf8.encode(jsonEncode({
        'name': name,
        'mimeType': DriveFileEntry.folderMime,
        'parents': [parentId],
      }))),
    );
    final decoded = jsonDecode(res.bodyText);
    if (decoded is Map<String, dynamic> && decoded['id'] is String) {
      return decoded['id'] as String;
    }
    throw DriveApiException(500, yxTr('创建 appDataFolder 目录失败'));
  }

  Future<CloudHttpResponse> _authorizedRequest(
    String method,
    Uri uri, {
    Map<String, String> headers = const <String, String>{},
    Uint8List? bodyBytes,
  }) async {
    var token = await _accessToken(forceRefresh: false);
    var res = await _http.request(
      method,
      uri,
      headers: {...headers, 'authorization': 'Bearer $token'},
      bodyBytes: bodyBytes,
    );
    if (res.status == 401) {
      token = await _accessToken(forceRefresh: true);
      res = await _http.request(
        method,
        uri,
        headers: {...headers, 'authorization': 'Bearer $token'},
        bodyBytes: bodyBytes,
      );
    }
    if (res.status < 200 || res.status >= 300) {
      throw DriveApiException(res.status,
          yxTr('Google Drive 返回 HTTP {status}', {'status': res.status}));
    }
    return res;
  }

  static DriveFileEntry _parseEntry(Map<String, dynamic> m) {
    final sizeRaw = m['size'];
    final size = sizeRaw is int
        ? sizeRaw
        : (sizeRaw is String ? int.tryParse(sizeRaw) ?? 0 : 0);
    final modRaw = m['modifiedTime'];
    final modMs = modRaw is String
        ? (DateTime.tryParse(modRaw)?.millisecondsSinceEpoch ?? 0)
        : 0;
    return DriveFileEntry(
      id: m['id'] as String? ?? '',
      name: m['name'] as String? ?? '',
      mimeType: m['mimeType'] as String? ?? '',
      size: size,
      modifiedTimeMs: modMs,
    );
  }
}
