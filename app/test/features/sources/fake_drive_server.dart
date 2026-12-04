// 测试用的假 Drive 接口：只实现音匣用到的那几条——应用数据目录
// （spaces=appDataFolder）下的查询、建目录、multipart 新建、media 覆盖、删除，
// 以及按 id 读元数据和内容。音乐文件夹那一侧（spaces=drive）别的用例各有各的
// 小假服务，这里不管。
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

class _Node {
  _Node(this.id, this.name, {required this.isDir});
  final String id;
  final String name;
  final bool isDir;
  Uint8List bytes = Uint8List(0);
  int modified = 0;
  final children = <_Node>[];
}

/// 用法：`final drive = await FakeDriveServer.start();`，把 [endpoint] /
/// [uploadEndpoint] 交给 GoogleDriveProvider。[requests] 记下每个请求
/// （`METHOD /path?query`），[names] / [bytes] 按路径看树。
class FakeDriveServer {
  FakeDriveServer._(this._server) {
    _byId[_appData.id] = _appData;
  }

  final HttpServer _server;
  final _appData = _Node('appDataFolder', 'appDataFolder', isDir: true);
  final _byId = <String, _Node>{};
  final requests = <String>[];
  int _clock = 0;
  int _nextId = 1;

  /// 写请求（建目录 / 新建 / 覆盖）从第几笔起返回 403 storageQuotaExceeded；
  /// null 表示不模拟。
  int? failWritesFrom;
  int writes = 0;

  static Future<FakeDriveServer> start() async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final drive = FakeDriveServer._(server);
    server.listen(drive._handle);
    return drive;
  }

  Uri get endpoint => Uri.parse('http://127.0.0.1:${_server.port}/drive/v3');
  Uri get uploadEndpoint =>
      Uri.parse('http://127.0.0.1:${_server.port}/upload/drive/v3');

  Future<void> close() => _server.close(force: true);

  /// `appDataFolder/a/b` 目录下的名字（按创建顺序）；目录不存在为 null。
  List<String>? names(String path) {
    final node = _find(path);
    if (node == null || !node.isDir) return null;
    return [for (final child in node.children) child.name];
  }

  Uint8List? bytes(String path) {
    final node = _find(path);
    return node == null || node.isDir ? null : node.bytes;
  }

  /// 直接往树里放一份文件（目录顺手建），同名不合并——用来摆「两份同名」
  /// 的现场。[olderThan] 为真时把它标成比已有的旧。
  void put(String path, String text, {bool older = false}) {
    final slash = path.lastIndexOf('/');
    final dir = _mkdir(path.substring(0, slash));
    final node =
        _Node('seed-${_nextId++}', path.substring(slash + 1), isDir: false)
          ..bytes = Uint8List.fromList(utf8.encode(text));
    node.modified = older ? _clock : ++_clock;
    dir.children.add(node);
    _byId[node.id] = node;
  }

  _Node _mkdir(String path) {
    var at = _appData;
    for (final part in path.split('/').skip(1)) {
      final next =
          at.children.where((c) => c.isDir && c.name == part).firstOrNull;
      if (next == null) {
        final created = _Node('seed-${_nextId++}', part, isDir: true)
          ..modified = ++_clock;
        at.children.add(created);
        _byId[created.id] = created;
        at = created;
      } else {
        at = next;
      }
    }
    return at;
  }

  _Node? _find(String path) {
    var at = _appData;
    for (final part in path.split('/').skip(1)) {
      final next = at.children.where((c) => c.name == part).firstOrNull;
      if (next == null) return null;
      at = next;
    }
    return at;
  }

  static final _query = RegExp(
      r"^(?:name = '((?:\\.|[^'])*)' and )?'([A-Za-z0-9_-]+)' in parents and trashed=false$");

  Future<void> _handle(HttpRequest request) async {
    final response = request.response;
    final path = request.uri.path;
    final query = request.uri.queryParameters;
    requests.add('${request.method} $path'
        '${request.uri.query.isEmpty ? '' : '?${request.uri.query}'}');
    response.headers.contentType = ContentType.json;
    try {
      final body = await request
          .fold<List<int>>(<int>[], (all, chunk) => all..addAll(chunk));
      if (request.headers.value(HttpHeaders.authorizationHeader) !=
          'Bearer token') {
        response.statusCode = 401;
        response.write(jsonEncode({
          'error': {'code': 401}
        }));
      } else if (path == '/drive/v3/files' && request.method == 'GET') {
        final match = _query.firstMatch(query['q'] ?? '');
        final parent = match == null ? null : _byId[match.group(2)];
        final name =
            match?.group(1)?.replaceAll(r"\'", "'").replaceAll(r'\\', r'\');
        response.write(jsonEncode({
          'files': [
            if (parent != null)
              for (final child in parent.children)
                if (name == null || child.name == name) _json(child),
          ],
        }));
      } else if (path == '/drive/v3/files' && request.method == 'POST') {
        final meta = jsonDecode(utf8.decode(body)) as Map<String, dynamic>;
        final parent = _byId[(meta['parents'] as List).single]!;
        if (await _writeOk(response)) {
          final node = _Node('id-${_nextId++}', meta['name'] as String,
              isDir: meta['mimeType'] == 'application/vnd.google-apps.folder')
            ..modified = ++_clock;
          parent.children.add(node);
          _byId[node.id] = node;
          response.write(jsonEncode({'id': node.id}));
        }
      } else if (path == '/upload/drive/v3/files' &&
          request.method == 'POST' &&
          query['uploadType'] == 'multipart') {
        final parts = _multipart(
            request.headers.value(HttpHeaders.contentTypeHeader)!, body);
        final parent = _byId[(parts.meta['parents'] as List).single]!;
        if (await _writeOk(response)) {
          final node = _Node('id-${_nextId++}', parts.meta['name'] as String,
              isDir: false)
            ..bytes = Uint8List.fromList(parts.data)
            ..modified = ++_clock;
          parent.children.add(node);
          _byId[node.id] = node;
          response.write(jsonEncode({'id': node.id}));
        }
      } else if (path.startsWith('/upload/drive/v3/files/') &&
          request.method == 'PATCH') {
        final node = _byId[path.substring('/upload/drive/v3/files/'.length)];
        if (node == null) {
          response.statusCode = 404;
          response.write(jsonEncode({
            'error': {'code': 404}
          }));
        } else if (await _writeOk(response)) {
          node.bytes = Uint8List.fromList(body);
          node.modified = ++_clock;
          response.write(jsonEncode({'id': node.id}));
        }
      } else if (path.startsWith('/drive/v3/files/')) {
        final node = _byId[path.substring('/drive/v3/files/'.length)];
        if (node == null) {
          response.statusCode = 404;
          response.write(jsonEncode({
            'error': {'code': 404}
          }));
        } else if (request.method == 'DELETE') {
          _byId.remove(node.id);
          for (final owner in _byId.values) {
            owner.children.remove(node);
          }
          response.statusCode = 204;
        } else if (query['alt'] == 'media') {
          response.headers.contentType =
              ContentType('application', 'octet-stream');
          // 和真 Drive 一样认单段 Range。
          final range = RegExp(r'^bytes=(\d*)-(\d*)$')
              .firstMatch(request.headers.value(HttpHeaders.rangeHeader) ?? '');
          if (range == null) {
            response.add(node.bytes);
          } else {
            final from = int.tryParse(range.group(1)!) ?? 0;
            final to = range.group(2)!.isEmpty
                ? node.bytes.length - 1
                : int.tryParse(range.group(2)!)!;
            response.statusCode = 206;
            response.headers.set(HttpHeaders.contentRangeHeader,
                'bytes $from-$to/${node.bytes.length}');
            response.add(node.bytes.sublist(from, to + 1));
          }
        } else {
          response.write(jsonEncode(_json(node)));
        }
      } else {
        response.statusCode = 404;
        response.write(jsonEncode({
          'error': {'code': 404}
        }));
      }
    } finally {
      await response.close();
    }
  }

  /// 写请求计数；到 [failWritesFrom] 那一笔起报配额满（已经把响应写好了）。
  Future<bool> _writeOk(HttpResponse response) async {
    writes++;
    if (failWritesFrom != null && writes >= failWritesFrom!) {
      response.statusCode = 403;
      response.write(jsonEncode({
        'error': {
          'code': 403,
          'message': 'The storage quota has been exceeded.',
          'errors': [
            {'reason': 'storageQuotaExceeded'}
          ],
        }
      }));
      return false;
    }
    return true;
  }

  Map<String, dynamic> _json(_Node node) => {
        'id': node.id,
        'name': node.name,
        'mimeType':
            node.isDir ? 'application/vnd.google-apps.folder' : 'audio/mpeg',
        if (!node.isDir) 'size': '${node.bytes.length}',
        'modifiedTime': DateTime.fromMillisecondsSinceEpoch(
                DateTime.utc(2026, 1, 1).millisecondsSinceEpoch +
                    node.modified * 1000)
            .toIso8601String(),
      };

  static ({Map<String, dynamic> meta, List<int> data}) _multipart(
      String contentType, List<int> body) {
    final boundary =
        RegExp('boundary="?([^";]+)"?').firstMatch(contentType)!.group(1)!;
    final text = latin1.decode(body);
    final parts = text
        .split('--$boundary')
        .where((part) => part.trim().isNotEmpty && part.trim() != '--')
        .map((part) {
      final at = part.indexOf('\r\n\r\n');
      var content = part.substring(at + 4);
      if (content.endsWith('\r\n')) {
        content = content.substring(0, content.length - 2);
      }
      return content;
    }).toList();
    return (
      meta: jsonDecode(parts[0]) as Map<String, dynamic>,
      data: latin1.encode(parts[1]),
    );
  }
}
