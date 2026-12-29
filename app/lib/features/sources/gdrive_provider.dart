// design.md §19.5.2：Drive v3 目录分页和按文件 ID 流式读取；§19.14 落地注：
// 应用专用隐藏目录（appDataFolder）里的读写，投递箱同步靠它。
//
// 路径的约定分两种：音乐文件夹那边第一段是文件夹 id（`<folderId>/<名字>/…`），
// 只读；`appDataFolder/<名字>/…` 是应用数据目录，按名字一层层找 / 建，可以写。
// 两种都是「相对账号根」的正斜杠路径（StorageProvider 的约定）。
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:yinxia/l10n/yx_l10n.dart';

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
  throw FormatException(yxTr('请粘贴 Google Drive 网页中该文件夹的链接'));
}

class GoogleDriveProvider extends StorageProvider {
  /// 不传 [client] 时直连。走不走代理由 AccountRepository 按「网络代理」设置
  /// 决定（design.md §19.2 #23，FR-7.7），它建的连接池会带 findProxy 传进来。
  GoogleDriveProvider(this._token,
      {HttpClient? client,
      Uri? endpoint,
      Uri? uploadEndpoint,
      bool canWrite = true,
      bool? canWriteDrive})
      : _client = client ?? storageHttpClient(),
        _endpoint = endpoint ?? Uri.https('www.googleapis.com', '/drive/v3'),
        _uploadEndpoint = uploadEndpoint ??
            Uri.https('www.googleapis.com', '/upload/drive/v3'),
        _canWrite = canWrite,
        _canWriteDrive = canWriteDrive ?? canWrite;

  final Future<String> Function({required bool forceRefresh}) _token;
  final HttpClient _client;
  final Uri _endpoint;

  /// 上传走另一个主机路径（/upload/drive/v3）。
  final Uri _uploadEndpoint;
  final bool _canWrite;
  final bool _canWriteDrive;
  // Google Drive API v3 单用户配额为 12,000 req/min（200 req/s）；20 req/s + 8 并发
  // 留足 10 倍安全余量，且下方保留 429 指数退避重试，大幅加快海量曲库首次扫描。
  final _limiter = StorageRateLimiter(20);
  static const _timeout = Duration(seconds: 20);
  static const _uploadTimeout = Duration(seconds: 120);

  /// Drive v3 `uploadType=multipart` / `media` 单次上限 5 MB；超过 4 MB 自动走
  /// `uploadType=resumable`，确保较长的 192k AAC 省流副本也能稳定上传。
  static const _resumableThreshold = 4 * 1024 * 1024;
  static const _folder = 'application/vnd.google-apps.folder';
  static const _shortcut = 'application/vnd.google-apps.shortcut';
  static const _fields = 'id,name,mimeType,size,modifiedTime,trashed';
  static const _listFields =
      'id,name,mimeType,size,modifiedTime,trashed,shortcutDetails(targetId,targetMimeType)';
  static final _id = RegExp(r'^[A-Za-z0-9_-]+$');
  static final _random = Random.secure();

  /// 应用专用隐藏目录在路径里的写法：`appDataFolder/<名字>/…`。没有哪个文件
  /// 的 id 叫这个，所以和「第一段是文件夹 id」的写法不会撞。
  static const appData = 'appDataFolder';

  /// 查过 / 建过的文件夹 id，按路径记。整理一轮里同一条路径要写好几次，
  /// 不用每次逐层去问。
  final _folders = <String, String>{};

  @override
  String get kind => 'gdrive';

  @override
  StorageCaps get caps => StorageCaps(
      canWrite: _canWrite,
      rangeRead: true,
      maxConcurrent: 8,
      requestsPerSec: 20);

  /// [canWrite] 为假只可能是桌面上升级前连的账号：refresh token 只带授权
  /// 当时点头的 drive.readonly，要重新授权一次。
  @override
  StorageException? get writeBlocked => _canWrite
      ? null
      : StorageException(StorageErrorCode.authRequired,
          yxTr('Google Drive 需要重新授权一次才能存同步数据：到「音乐源」里点「重新授权」'));

  /// 是否拥有向用户可见 Google Drive 目录新建文件夹/上传歌曲的写权限（`drive` scope）。
  bool get canWriteDrive => _canWriteDrive;

  StorageException? get driveWriteBlocked => _canWriteDrive
      ? null
      : StorageException(StorageErrorCode.authRequired,
          yxTr('Google Drive 需要重新授权写入权限才能新建文件夹和上传歌曲：请点「重新授权」'));

  void _checkDriveWritable() {
    if (!_canWriteDrive) throw driveWriteBlocked!;
  }

  /// 在指定父目录（`'root'` 或合法文件夹 ID）下查找同名非目录文件（未进回收站）。
  Future<RemoteEntry?> findChildFile(String parentId, String name) async {
    final pid = _checkId(parentId);
    final trimmed = name.trim();
    if (trimmed.isEmpty) return null;
    final data = await _json('GET', 'files', {
      'q': "'$pid' in parents and name=${_quote(trimmed)} "
          "and mimeType!='$_folder' and trashed=false",
      'spaces': 'drive',
      'supportsAllDrives': 'true',
      'includeItemsFromAllDrives': 'true',
      'fields': 'files($_fields)',
      'pageSize': '5',
    });
    final files = (data['files'] as List? ?? const [])
        .whereType<Map<String, dynamic>>()
        .toList();
    if (files.isEmpty) return null;
    files.sort((a, b) => _modified(b).compareTo(_modified(a)));
    final hit = files.first;
    return _entry(hit, hit['name'] as String? ?? trimmed);
  }

  /// 在指定父目录（`'root'` 或文件夹 ID）下查找或新建用户可见文件夹。
  /// 若同名文件夹已存在则直接返回已有目录（[existed] = true），避免重复建目录。
  Future<({RemoteEntry entry, bool existed})> createUserFolder(
    String parentId,
    String name,
  ) async {
    _checkDriveWritable();
    final pid = _checkId(parentId);
    final trimmed = name.trim();
    if (trimmed.isEmpty ||
        trimmed.contains('/') ||
        trimmed.contains('\\') ||
        trimmed == '.' ||
        trimmed == '..') {
      throw StorageException(StorageErrorCode.protocol, yxTr('文件夹名称无效'));
    }
    final existing = await _json('GET', 'files', {
      'q': "'$pid' in parents and name=${_quote(trimmed)} "
          "and mimeType='$_folder' and trashed=false",
      'spaces': 'drive',
      'supportsAllDrives': 'true',
      'includeItemsFromAllDrives': 'true',
      'fields': 'files($_fields)',
      'pageSize': '5',
    });
    final hits = (existing['files'] as List? ?? const [])
        .whereType<Map<String, dynamic>>()
        .toList();
    if (hits.isNotEmpty) {
      final f = hits.first;
      return (entry: _entry(f, f['name'] as String? ?? trimmed), existed: true);
    }
    final created = await _json(
      'POST',
      'files',
      const {'fields': _fields, 'supportsAllDrives': 'true'},
      body: utf8.encode(jsonEncode({
        'name': trimmed,
        'mimeType': _folder,
        'parents': [pid],
      })),
      contentType: 'application/json; charset=UTF-8',
      ok: const {200, 201},
    );
    return (
      entry: _entry(created, created['name'] as String? ?? trimmed),
      existed: false,
    );
  }

  /// 流式分块上传本地文件到用户可见 Google Drive 目录（`uploadType=resumable`）。
  ///
  /// 逐块从磁盘流式写出 HTTP 请求体，不把整首 50 MB 无损 FLAC 读进内存，避免手机 OOM。
  Future<RemoteEntry> uploadFileToFolder({
    required String parentId,
    required String name,
    required File file,
    String mimeType = 'application/octet-stream',
    String? existingFileId,
    void Function(int sent, int total)? onProgress,
    bool Function()? isCancelled,
  }) async {
    _checkDriveWritable();
    final pid = _checkId(parentId);
    final total = await file.length();
    final method = existingFileId == null ? 'POST' : 'PATCH';
    final path = existingFileId == null
        ? 'files'
        : 'files/${_checkId(existingFileId)}';
    final metadata = existingFileId == null
        ? <String, dynamic>{
            'name': name,
            'parents': [pid],
          }
        : <String, dynamic>{'name': name};

    final initResponse = await _send(
      method,
      path,
      const {
        'uploadType': 'resumable',
        'supportsAllDrives': 'true',
        'fields': _fields,
      },
      body: utf8.encode(jsonEncode(metadata)),
      contentType: 'application/json; charset=UTF-8',
      extraHeaders: {
        'X-Upload-Content-Type': mimeType,
        'X-Upload-Content-Length': '$total',
      },
      upload: true,
      ok: const {200, 201},
    );
    final location = initResponse.headers.value(HttpHeaders.locationHeader);
    await initResponse.drain<void>();
    if (location == null || location.isEmpty) {
      throw StorageException(
          StorageErrorCode.protocol, yxTr('Google Drive 未返回上传会话地址'));
    }

    final uploadUri = Uri.parse(location);
    try {
      final request = await _client.openUrl('PUT', uploadUri).timeout(_timeout);
      request.followRedirects = false;
      request.headers.set(HttpHeaders.contentTypeHeader, mimeType);
      request.contentLength = total;

      var sent = 0;
      await for (final chunk in file.openRead()) {
        if (isCancelled?.call() == true) {
          request.abort();
          throw StorageException(StorageErrorCode.offline, yxTr('已取消上传'));
        }
        request.add(chunk);
        sent += chunk.length;
        onProgress?.call(sent, total);
      }

      final response = await request.close().timeout(
        const Duration(seconds: 300),
        onTimeout: () {
          request.abort();
          throw StorageException(
              StorageErrorCode.offline, yxTr('上传到 Google Drive 超时'));
        },
      );
      final status = response.statusCode;
      if (status == 200 || status == 201) {
        final bodyText =
            await response.timeout(_timeout).transform(utf8.decoder).join();
        final decoded = bodyText.trim().isEmpty ? null : jsonDecode(bodyText);
        if (decoded is Map<String, dynamic> && decoded['id'] is String) {
          return _entry(decoded, decoded['name'] as String? ?? name);
        }
        return RemoteEntry(
          name,
          isDir: false,
          size: total,
          mtimeSec: DateTime.now().millisecondsSinceEpoch ~/ 1000,
        );
      }
      final reason = await _errorReason(response);
      throw _failure(status, reason);
    } on StorageException {
      rethrow;
    } on TimeoutException {
      throw StorageException(
          StorageErrorCode.offline, yxTr('上传到 Google Drive 超时'));
    } on SocketException {
      throw StorageException(
          StorageErrorCode.offline, yxTr('无法连接 Google Drive'));
    } on HandshakeException {
      throw StorageException(
          StorageErrorCode.offline, yxTr('无法验证 Google Drive 的 HTTPS 连接'));
    } on HttpException {
      throw StorageException(
          StorageErrorCode.protocol, yxTr('Google Drive 的 HTTP 连接中断'));
    }
  }

  @override
  Future<void> ensureAuthorized() async => _token(forceRefresh: false);

  Future<({String email, String name})> account() async {
    final json = await _json(
        'GET', 'about', {'fields': 'user(emailAddress,displayName)'});
    final user = json['user'];
    final email = user is Map ? user['emailAddress'] : null;
    if (email is! String || email.isEmpty) {
      throw StorageException(
          StorageErrorCode.protocol, yxTr('Google Drive 未返回账号邮箱'));
    }
    final name = user is Map ? user['displayName'] : null;
    return (
      email: email.toLowerCase(),
      name: name is String && name.isNotEmpty ? name : email
    );
  }

  Future<RemoteEntry> folder(String id) async {
    const fields = '$_fields,shortcutDetails(targetId,targetMimeType)';
    final item = await _json('GET', 'files/${_checkId(id)}', {
      'fields': fields,
      'supportsAllDrives': 'true',
    });
    if (item['mimeType'] != _folder || item['trashed'] == true) {
      final shortcut = item['shortcutDetails'];
      final target = shortcut is Map && shortcut['targetMimeType'] == _folder
          ? shortcut['targetId']
          : null;
      if (item['trashed'] != true && target is String && target != id) {
        final actual = await _json('GET', 'files/${_checkId(target)}', {
          'fields': _fields,
          'supportsAllDrives': 'true',
        });
        if (actual['mimeType'] == _folder && actual['trashed'] != true) {
          return _entry(actual, actual['name'] as String);
        }
      }
      throw StorageException(
          StorageErrorCode.notFound, yxTr('该链接没有指向可访问的 Google Drive 文件夹'));
    }
    return _entry(item, item['name'] as String);
  }

  @override
  Future<List<RemoteEntry>> list(String dir, {String? dirLocator}) async {
    if (_inAppData(dir)) {
      return _withFolders(() => _listAppData(dir, dirLocator));
    }
    final id =
        dirLocator ?? (dir.isEmpty ? 'root' : (await stat(dir))?.locator);
    if (id == null) return [];
    final files = <Map<String, dynamic>>[];
    final tokens = <String>{};
    String? page;
    do {
      final data = await _json('GET', 'files', {
        'q': "'${_checkId(id)}' in parents and trashed=false",
        'spaces': 'drive',
        'supportsAllDrives': 'true',
        'includeItemsFromAllDrives': 'true',
        'fields': 'nextPageToken,incompleteSearch,files($_listFields)',
        'pageSize': '1000',
        if (page != null) 'pageToken': page,
      });
      if (data['incompleteSearch'] == true || data['files'] is! List) {
        throw StorageException(
            StorageErrorCode.protocol, yxTr('Google Drive 目录返回不完整'));
      }
      for (final file in (data['files'] as List).cast<Map<String, dynamic>>()) {
        final mime = file['mimeType'] as String;
        if (mime == _folder ||
            !mime.startsWith('application/vnd.google-apps.')) {
          files.add(file);
        } else if (mime == _shortcut) {
          final shortcut = file['shortcutDetails'];
          final targetId = shortcut is Map ? shortcut['targetId'] : null;
          final targetMime =
              shortcut is Map ? shortcut['targetMimeType'] : null;
          if (targetMime == _folder &&
              targetId is String &&
              _id.hasMatch(targetId)) {
            files.add({
              ...file,
              'id': targetId,
              'mimeType': _folder,
            });
          }
        }
      }
      page = data['nextPageToken'] as String?;
      if (page != null && !tokens.add(page)) {
        throw StorageException(
            StorageErrorCode.protocol, yxTr('Google Drive 目录分页重复'));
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

  /// 发现不在 `My Drive` 根目录下的顶层文件夹（例如 Google Drive 桌面版同步的
  /// 「Computers / 电脑」目录与「与我共享」顶层目录）。
  ///
  /// Google Drive API v3 没有专门列举 `Computers` 根的端点；这里查出可见文件夹集合
  /// 并拿到 `My Drive` 真实根 ID，把父节点既不是 `My Drive` 根、也不在已知文件夹集合中
  /// 的节点作为顶层入口（子目录仍挂在父文件夹下逐层进入）。
  Future<List<RemoteEntry>> listOtherRootFolders() async {
    String? myDriveRootId;
    try {
      final rootMeta = await _json('GET', 'files/root', {'fields': 'id'});
      final rid = rootMeta['id'];
      if (rid is String && _id.hasMatch(rid)) myDriveRootId = rid;
    } on Object {
      // 取不到真实 root ID 时退回只看无 parents 节点，不阻断浏览。
    }

    final all = <Map<String, dynamic>>[];
    final tokens = <String>{};
    String? page;
    var pages = 0;
    const maxPages = 3;
    do {
      final data = await _json('GET', 'files', {
        'q': "mimeType='$_folder' and trashed=false",
        'spaces': 'drive',
        'supportsAllDrives': 'true',
        'includeItemsFromAllDrives': 'true',
        'fields': 'nextPageToken,files(id,name,mimeType,parents,modifiedTime)',
        'pageSize': '1000',
        if (page != null) 'pageToken': page,
      });
      final items = data['files'];
      if (items is! List) break;
      for (final raw in items) {
        if (raw is Map<String, dynamic> &&
            raw['id'] is String &&
            raw['name'] is String) {
          all.add(raw);
        }
      }
      page = data['nextPageToken'] as String?;
      pages++;
    } while (page != null && pages < maxPages && tokens.add(page));

    final truncated = page != null;
    final knownIds = {for (final f in all) f['id'] as String};
    final out = <RemoteEntry>[];
    final seen = <String>{};

    for (final f in all) {
      final id = f['id'] as String;
      if (!seen.add(id)) continue;
      if (id == myDriveRootId) continue;
      final rawParents = f['parents'];
      final parents = rawParents is List
          ? [
              for (final p in rawParents)
                if (p is String) p
            ]
          : const <String>[];
      final inMyDriveRoot =
          myDriveRootId != null && parents.contains(myDriveRootId);
      if (inMyDriveRoot) continue;
      final hasKnownParent = parents.any(knownIds.contains);
      if (hasKnownParent) continue;
      // 如果文件夹总数超过 3000 被截断，仅保留真正无父节点的顶层目录，避免把深层子目录误列在根上。
      if (truncated && parents.isNotEmpty) continue;
      out.add(_entry(f, _segment(f, duplicate: false)));
    }

    out.sort((a, b) => a.name.toLowerCase().compareTo(b.name.toLowerCase()));
    return out;
  }

  /// 按名称全局搜索 Google Drive 文件夹（覆盖 My Drive、Computers 电脑同步目录与共享文件夹）。
  Future<List<RemoteEntry>> searchFolders(String query) async {
    final trimmed = query.trim();
    if (trimmed.isEmpty) return const [];
    final escaped = trimmed.replaceAll(r'\', r'\\').replaceAll("'", r"\'");
    final data = await _json('GET', 'files', {
      'q': "mimeType='$_folder' and trashed=false and name contains '$escaped'",
      'spaces': 'drive',
      'supportsAllDrives': 'true',
      'includeItemsFromAllDrives': 'true',
      'fields': 'files($_fields)',
      'pageSize': '50',
      'orderBy': 'modifiedTime desc',
    });
    final items = data['files'];
    if (items is! List) return const [];
    final out = <RemoteEntry>[];
    for (final raw in items) {
      if (raw is Map<String, dynamic> &&
          raw['id'] is String &&
          raw['name'] is String) {
        out.add(_entry(raw, _segment(raw, duplicate: false)));
      }
    }
    return out;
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
          mtimeSec: _modified(file) ~/ 1000);

  static int _modified(Map<String, dynamic> file) =>
      DateTime.tryParse(file['modifiedTime'] as String? ?? '')
          ?.millisecondsSinceEpoch ??
      0;

  static bool _inAppData(String path) =>
      path == appData || path.startsWith('$appData/');

  @override
  Future<RemoteEntry?> stat(String path) async {
    if (_inAppData(path)) return _withFolders(() => _statAppData(path));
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
      throw StorageException(
          StorageErrorCode.notFound, yxTr('找不到 Google Drive 文件'));
    }
    final range = start != null || endInclusive != null;
    final response = await _send('GET', 'files/${_checkId(id)}',
        {'alt': 'media', 'supportsAllDrives': 'true'},
        range: range ? 'bytes=${start ?? 0}-${endInclusive ?? ''}' : null,
        ok: const {200, 206});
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
      throw StorageException(
          StorageErrorCode.protocol, yxTr('Google Drive 返回的音频区间与曲库不符，请重扫'));
    }
    return RemoteBody(response.timeout(_timeout),
        totalLength: file.size,
        contentLength: expected,
        contentType: response.headers.contentType?.mimeType);
  }

  // —— 应用数据目录（投递箱同步，§19.14 落地注）——

  /// [dirLocator] 给了就用它（列目录拿到的文件夹 id），不然按名字一层层找；
  /// 哪一层没有就当目录不存在。
  Future<List<RemoteEntry>> _listAppData(String dir, String? dirLocator) async {
    final parent = dirLocator ?? await _folderId(dir);
    if (parent == null) {
      throw StorageException(
          StorageErrorCode.notFound, yxTr('Google Drive 上没有这个目录'));
    }
    final files = await _dedupe(await _children(parent));
    return [
      for (final file in files)
        _entry(file,
            '${dir.isEmpty ? '' : '$dir/'}${_segment(file, duplicate: false)}'),
    ];
  }

  Future<RemoteEntry?> _statAppData(String path) async {
    if (path == appData) {
      return RemoteEntry(path,
          size: 0, mtimeSec: 0, isDir: true, label: appData, locator: appData);
    }
    final slash = path.lastIndexOf('/');
    final parent = await _folderId(path.substring(0, slash));
    if (parent == null) return null;
    final hits = await _children(parent, name: path.substring(slash + 1));
    if (hits.isEmpty) return null;
    hits.sort((a, b) => _modified(b).compareTo(_modified(a)));
    return _entry(hits.first, path);
  }

  /// `appDataFolder/a/b` → 文件夹 id；中途哪一层没有就 null。查到的每一层
  /// 都记进 [_folders]。
  Future<String?> _folderId(String path) async {
    final cached = _folders[path];
    if (cached != null) return cached;
    final parts = path.split('/');
    var parent = appData;
    var at = appData;
    for (var i = 1; i < parts.length; i++) {
      at = '$at/${parts[i]}';
      final id = _folders[at] ?? await _childFolder(parent, parts[i]);
      if (id == null) return null;
      _folders[at] = id;
      parent = id;
    }
    return parent;
  }

  Future<String> _ensureFolder(String path) async {
    final existing = await _folderId(path);
    if (existing != null) return existing;
    final slash = path.lastIndexOf('/');
    final parent = await _ensureFolder(path.substring(0, slash));
    final created = await _createFolder(parent, path.substring(slash + 1));
    _folders[path] = created;
    return created;
  }

  Future<String?> _childFolder(String parent, String name) async {
    final hits = await _children(parent, name: name);
    return hits
        .where((f) => f['mimeType'] == _folder)
        .map((f) => f['id'] as String)
        .firstOrNull;
  }

  /// 列（或按名字查）一个文件夹下的东西，分页走完。只在应用数据目录里用。
  Future<List<Map<String, dynamic>>> _children(String parent,
      {String? name}) async {
    final out = <Map<String, dynamic>>[];
    final tokens = <String>{};
    String? page;
    do {
      final data = await _json('GET', 'files', {
        'q': [
          if (name != null) 'name = ${_quote(name)} and ',
          "'$parent' in parents and trashed=false",
        ].join(),
        'spaces': appData,
        'fields': 'nextPageToken,incompleteSearch,files($_fields)',
        'pageSize': '1000',
        if (page != null) 'pageToken': page,
      });
      if (data['incompleteSearch'] == true || data['files'] is! List) {
        throw StorageException(
            StorageErrorCode.protocol, yxTr('Google Drive 目录返回不完整'));
      }
      out.addAll((data['files'] as List).cast<Map<String, dynamic>>());
      page = data['nextPageToken'] as String?;
      if (page != null && !tokens.add(page)) {
        throw StorageException(
            StorageErrorCode.protocol, yxTr('Google Drive 目录分页重复'));
      }
    } while (page != null);
    return out;
  }

  /// 同名的文件只留 modifiedTime 最新的一份，其余删掉（两台设备同时建、或
  /// 写到一半断线留下的）。删不掉不影响这次的结果。
  Future<List<Map<String, dynamic>>> _dedupe(
      List<Map<String, dynamic>> files) async {
    final newest = <String, Map<String, dynamic>>{};
    final kept = <Map<String, dynamic>>[];
    for (final file in files) {
      if (file['mimeType'] == _folder) {
        kept.add(file);
        continue;
      }
      final name = file['name'] as String;
      final seen = newest[name];
      if (seen == null) {
        newest[name] = file;
        kept.add(file);
      } else if (_modified(file) > _modified(seen)) {
        kept.remove(seen);
        newest[name] = file;
        kept.add(file);
        await _tryDelete(seen['id'] as String);
      } else {
        await _tryDelete(file['id'] as String);
      }
    }
    return kept;
  }

  /// 记住的文件夹 id 可能已经不在了（用户在 Google Drive 里清过应用数据）：
  /// 带缓存的那次请求报 notFound 就把缓存清掉重来一遍。
  Future<T> _withFolders<T>(Future<T> Function() action) async {
    try {
      return await action();
    } on StorageException catch (e) {
      if (e.code != StorageErrorCode.notFound || _folders.isEmpty) rethrow;
      _folders.clear();
      return action();
    }
  }

  /// 写操作只认应用数据目录里的路径；音乐文件夹那一侧只读。
  void _checkWritable(String path) {
    if (!_inAppData(path)) {
      throw StorageException(StorageErrorCode.unsupported,
          yxTr('Google Drive 的音乐文件夹是只读的，同步数据只放在应用数据目录'));
    }
    if (!_canWrite) throw writeBlocked!;
  }

  @override
  Future<void> mkdirs(String dir) async {
    _checkWritable(dir);
    await _withFolders(() => _ensureFolder(dir));
  }

  @override
  Future<void> writeFile(String path, Uint8List data) async {
    _checkWritable(path);
    await _withFolders(() async {
      final slash = path.lastIndexOf('/');
      final parent = await _ensureFolder(path.substring(0, slash));
      final name = path.substring(slash + 1);
      final existing = (await _children(parent, name: name))
          .where((f) => f['mimeType'] != _folder)
          .toList()
        ..sort((a, b) => _modified(b).compareTo(_modified(a)));
      final newest = existing.firstOrNull;
      // 有同名的就是覆盖（改最新那份），没有才新建；多出来的同名删掉。
      if (newest == null) {
        await _createFile(parent, name, data);
      } else {
        await _media('PATCH', newest['id'] as String, data);
      }
      for (final dup in existing.skip(1)) {
        await _tryDelete(dup['id'] as String);
      }
    });
  }

  @override
  Future<void> delete(String path) async {
    _checkWritable(path);
    await _withFolders(() async {
      final entry = await _statAppData(path);
      if (entry == null) {
        throw StorageException(
            StorageErrorCode.notFound, yxTr('Google Drive 上没有这个文件'));
      }
      await _json('DELETE', 'files/${entry.locator!}', const {},
          ok: const {200, 204});
    });
  }

  Future<String> _createFolder(String parent, String name) async {
    final data = await _json('POST', 'files', const {},
        body: utf8.encode(jsonEncode({
          'name': name,
          'mimeType': _folder,
          'parents': [parent]
        })),
        contentType: 'application/json; charset=UTF-8',
        ok: const {200, 201});
    return data['id'] as String;
  }

  /// 新建文件：4 MB 以内走单次 multipart/related，超出则自动走 resumable 上传。
  Future<void> _createFile(String parent, String name, List<int> data) async {
    if (data.length > _resumableThreshold) {
      await _resumableUpload(
        method: 'POST',
        path: 'files',
        metadata: {
          'name': name,
          'parents': [parent]
        },
        data: data,
      );
      return;
    }
    final boundary =
        'yinxia-${base64Url.encode(List.generate(12, (_) => _random.nextInt(256))).replaceAll('=', '')}';
    final body = BytesBuilder(copy: false)
      ..add(utf8.encode(
          '--$boundary\r\nContent-Type: application/json; charset=UTF-8\r\n\r\n'))
      ..add(utf8.encode(jsonEncode({
        'name': name,
        'parents': [parent]
      })))
      ..add(utf8.encode(
          '\r\n--$boundary\r\nContent-Type: application/octet-stream\r\n\r\n'))
      ..add(data)
      ..add(utf8.encode('\r\n--$boundary--\r\n'));
    await _json('POST', 'files', const {'uploadType': 'multipart'},
        body: body.takeBytes(),
        contentType: 'multipart/related; boundary=$boundary',
        upload: true,
        ok: const {200, 201});
  }

  /// 覆盖已有文件的内容：4 MB 以内走 uploadType=media，超出则走 resumable 上传。
  Future<void> _media(String method, String id, List<int> data) async {
    if (data.length > _resumableThreshold) {
      await _resumableUpload(
        method: method,
        path: 'files/${_checkId(id)}',
        data: data,
      );
      return;
    }
    await _json(method, 'files/${_checkId(id)}', const {'uploadType': 'media'},
        body: data, upload: true);
  }

  /// Google Drive v3 断点续传协议（两步：初始化会话拿 Location → PUT 上传内容）。
  Future<void> _resumableUpload({
    required String method,
    required String path,
    Map<String, dynamic>? metadata,
    required List<int> data,
  }) async {
    final initResponse = await _send(
      method,
      path,
      const {'uploadType': 'resumable'},
      body:
          metadata == null ? const <int>[] : utf8.encode(jsonEncode(metadata)),
      contentType: 'application/json; charset=UTF-8',
      extraHeaders: {
        'X-Upload-Content-Type': 'application/octet-stream',
        'X-Upload-Content-Length': '${data.length}',
      },
      upload: true,
      ok: const {200, 201},
    );
    final location = initResponse.headers.value(HttpHeaders.locationHeader);
    await initResponse.drain<void>();
    if (location == null || location.isEmpty) {
      throw StorageException(
          StorageErrorCode.protocol, yxTr('Google Drive 未返回上传会话地址'));
    }
    final uploadUri = Uri.parse(location);
    try {
      final request = await _client.openUrl('PUT', uploadUri).timeout(_timeout);
      request.followRedirects = false;
      request.headers
          .set(HttpHeaders.contentTypeHeader, 'application/octet-stream');
      request.contentLength = data.length;
      request.add(data);
      final response =
          await request.close().timeout(_uploadTimeout, onTimeout: () {
        request.abort();
        throw StorageException(
            StorageErrorCode.offline, yxTr('上传到 Google Drive 超时'));
      });
      final status = response.statusCode;
      if (status == 200 || status == 201) {
        await response.drain<void>();
        return;
      }
      final reason = await _errorReason(response);
      throw _failure(status, reason);
    } on TimeoutException {
      throw StorageException(
          StorageErrorCode.offline, yxTr('上传到 Google Drive 超时'));
    } on SocketException {
      throw StorageException(
          StorageErrorCode.offline, yxTr('无法连接 Google Drive'));
    } on HandshakeException {
      throw StorageException(
          StorageErrorCode.offline, yxTr('无法验证 Google Drive 的 HTTPS 连接'));
    } on HttpException {
      throw StorageException(
          StorageErrorCode.protocol, yxTr('Google Drive 的 HTTP 连接中断'));
    }
  }

  Future<void> _tryDelete(String id) async {
    try {
      await _json('DELETE', 'files/${_checkId(id)}', const {},
          ok: const {200, 204});
    } on StorageException {
      // 删不掉（网络、权限）不影响这一次；下次列目录还会再试。
    }
  }

  // —— HTTP ——

  Future<Map<String, dynamic>> _json(
      String method, String path, Map<String, String> query,
      {List<int>? body,
      String? contentType,
      bool upload = false,
      Set<int> ok = const {200}}) async {
    final response = await _send(method, path, query,
        body: body, contentType: contentType, upload: upload, ok: ok);
    final String text;
    try {
      text = await response.timeout(_timeout).transform(utf8.decoder).join();
    } on TimeoutException {
      throw StorageException(
          StorageErrorCode.offline, yxTr('连接 Google Drive 超时'));
    }
    return text.isEmpty ? const {} : jsonDecode(text) as Map<String, dynamic>;
  }

  Future<HttpClientResponse> _send(
          String method, String path, Map<String, String> query,
          {List<int>? body,
          String? contentType,
          String? range,
          Map<String, String>? extraHeaders,
          bool upload = false,
          Set<int> ok = const {200}}) =>
      _limiter.run(() async {
        final base = upload ? _uploadEndpoint : _endpoint;
        final uri =
            base.replace(path: '${base.path}/$path', queryParameters: query);
        final reqTimeout = upload ? _uploadTimeout : _timeout;
        try {
          for (final refresh in [false, true]) {
            final token = await _token(forceRefresh: refresh);
            final request =
                await _client.openUrl(method, uri).timeout(_timeout);
            request.followRedirects = false;
            request.headers
                .set(HttpHeaders.authorizationHeader, 'Bearer $token');
            request.headers.set(HttpHeaders.acceptEncodingHeader, 'identity');
            if (range != null) {
              request.headers.set(HttpHeaders.rangeHeader, range);
            }
            if (extraHeaders != null) {
              extraHeaders.forEach(request.headers.set);
            }
            if (body != null) {
              request.headers.set(HttpHeaders.contentTypeHeader,
                  contentType ?? 'application/octet-stream');
              request.contentLength = body.length;
              request.add(body);
            }
            final response =
                await request.close().timeout(reqTimeout, onTimeout: () {
              request.abort();
              throw StorageException(
                  StorageErrorCode.offline, yxTr('连接 Google Drive 超时'));
            });
            final status = response.statusCode;
            if (ok.contains(status)) return response;
            final reason = await _errorReason(response);
            if (status == 401 && !refresh) continue;
            throw _failure(status, reason);
          }
          throw StateError('Google Drive 请求未完成');
        } on TimeoutException {
          throw StorageException(
              StorageErrorCode.offline, yxTr('连接 Google Drive 超时'));
        } on SocketException {
          throw StorageException(
              StorageErrorCode.offline, yxTr('无法连接 Google Drive'));
        } on HandshakeException {
          throw StorageException(
              StorageErrorCode.offline, yxTr('无法验证 Google Drive 的 HTTPS 连接'));
        } on HttpException {
          throw StorageException(
              StorageErrorCode.protocol, yxTr('Google Drive 的 HTTP 连接中断'));
        }
      });

  /// 把错误正文读完（连接好复用），顺手取出 Google 给的 reason。
  static Future<String?> _errorReason(HttpClientResponse response) async {
    try {
      final text =
          await response.timeout(_timeout).transform(utf8.decoder).join();
      final error = jsonDecode(text);
      final errors = error is Map && error['error'] is Map
          ? (error['error'] as Map)['errors']
          : null;
      final first = errors is List && errors.isNotEmpty ? errors.first : null;
      return first is Map && first['reason'] is String
          ? first['reason'] as String
          : null;
    } on Object {
      // 正文不是 JSON、或者读一半断了：只按状态码报。
      return null;
    }
  }

  static StorageException _failure(int status, String? reason) =>
      StorageException(
          switch (status) {
            401 => StorageErrorCode.authRequired,
            403 => switch (reason) {
                'storageQuotaExceeded' ||
                'downloadQuotaExceeded' =>
                  StorageErrorCode.quota,
                'userRateLimitExceeded' ||
                'rateLimitExceeded' =>
                  StorageErrorCode.rateLimited,
                _ => StorageErrorCode.authRequired,
              },
            404 => StorageErrorCode.notFound,
            409 || 412 => StorageErrorCode.conflict,
            429 => StorageErrorCode.rateLimited,
            >= 500 => StorageErrorCode.offline,
            _ => StorageErrorCode.protocol,
          },
          switch (status) {
            401 => yxTr('Google Drive 登录已失效，请重新授权'),
            403 when reason == 'storageQuotaExceeded' =>
              yxTr('Google Drive 空间不够'),
            403 => yxTr('Google Drive 拒绝了请求（没有权限；老账号请到「音乐源」里重新授权一次）'),
            _ => yxTr('Google Drive 请求失败（HTTP {status}）', {'status': status}),
          });

  static String _quote(String value) =>
      "'${value.replaceAll(r'\', r'\\').replaceAll("'", r"\'")}'";

  static String _checkId(String id) {
    if (!_id.hasMatch(id)) {
      throw StorageException(
          StorageErrorCode.protocol, yxTr('Google Drive 文件 ID 无效'));
    }
    return id;
  }

  @override
  void close() => _client.close(force: true);
}
