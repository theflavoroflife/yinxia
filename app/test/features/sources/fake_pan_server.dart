// 测试用的假百度网盘开放接口：只实现音匣用到的那几条——uinfo、list、listall、
// meta / filemetas（带 dlink）、dlink 下载（认 Range、可以先 302）、建目录、
// locateupload + 单步上传、filemanager 删除。按官方文档的样子回 errno（HTTP 200
// 里带错误码），用例靠 [validTokens] / [expireDlinks] / [createErrno] 这些开关
// 摆出错现场。
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

class _Node {
  _Node(this.fsId, this.path, {required this.isDir});
  final int fsId;
  final String path;
  final bool isDir;
  Uint8List bytes = Uint8List(0);
  int mtime = 1700000000;
  final children = <_Node>[];
  String get name => path.substring(path.lastIndexOf('/') + 1);
}

/// 用法：`final pan = await FakePanServer.start('yinxia');`，把 [endpoint]
/// 同时交给 BaiduProvider 的 endpoint / locateEndpoint（回环 http 只给测试用）。
class FakePanServer {
  FakePanServer._(this._server, this._app) {
    _root = _Node(1, _app, isDir: true);
  }

  final HttpServer _server;
  final String _app;
  late final _Node _root;
  final requests = <String>[];
  int _nextId = 2;

  /// 哪些 access_token 算有效；默认只认 `token`。
  final validTokens = <String>{'token'};

  /// dlink 下载认哪些令牌；为空时和 [validTokens] 一样。
  final downloadTokens = <String>{};

  /// dlink 下载前几次回 `{"errno":31360}`（链接过期）；每次用掉一个。
  int expireDlinks = 0;

  /// dlink 下载先 302 到 /cdn/ 再给内容（和真接口一样）。
  bool redirectDownloads = false;

  /// dlink 下载无视 Range 回 200（服务端行为变了）。
  bool ignoreRange = false;

  /// 建目录固定回这个 errno（-8 已存在 / -10 空间满）；null 表示按树来。
  int? createErrno;

  /// 上传固定回这个 error_code（31064 路径错 / -10 空间满）；null 表示成功。
  int? uploadError;

  /// 删除结果里每个条目的 errno（-9 不存在 / 31034 频控）；null 表示 0。
  int? deleteInfoErrno;

  /// uinfo 回的账号（身份 = uk）。
  int uk = 123456;
  String name = '小明';

  static Future<FakePanServer> start(String appName) async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final pan = FakePanServer._(server, '/apps/$appName');
    server.listen(pan._handle);
    return pan;
  }

  Uri get endpoint => Uri.parse('http://127.0.0.1:${_server.port}');

  Future<void> close() => _server.close(force: true);

  /// 相对应用目录的路径（`Music/a.mp3`）。
  _Node? _find(String relative) {
    var at = _root;
    for (final part in relative.split('/')) {
      _Node? next;
      for (final child in at.children) {
        if (child.name == part) {
          next = child;
          break;
        }
      }
      if (next == null) return null;
      at = next;
    }
    return at;
  }

  /// 直接往树里放一份文件（目录顺手建）。
  void put(String relative, List<int> bytes, {int? mtime}) {
    final slash = relative.lastIndexOf('/');
    final dir = slash < 0 ? _root : _mkdir(relative.substring(0, slash))!;
    final node = _Node(_nextId++, '$_app/$relative', isDir: false)
      ..bytes = Uint8List.fromList(bytes)
      ..mtime = mtime ?? 1700000000 + _nextId;
    dir.children.add(node);
  }

  /// 建目录（已经有的直接返回）；[errno] 非空时只记请求、不动树。
  _Node? _mkdir(String relative) {
    var at = _root;
    var path = _app;
    for (final part in relative.split('/')) {
      path = '$path/$part';
      _Node? next;
      for (final child in at.children) {
        if (child.isDir && child.name == part) {
          next = child;
          break;
        }
      }
      if (next == null) {
        next = _Node(_nextId++, path, isDir: true);
        at.children.add(next);
      }
      at = next;
    }
    return at;
  }

  /// `dir` 下的名字（相对应用目录）；目录不存在为 null。
  List<String>? names(String dir) {
    final node = dir.isEmpty ? _root : _find(dir);
    if (node == null || !node.isDir) return null;
    return [for (final child in node.children) child.name];
  }

  Uint8List? bytes(String relative) {
    final node = _find(relative);
    return node == null || node.isDir ? null : node.bytes;
  }

  bool exists(String relative) => _find(relative) != null;

  List<_Node> _walk(_Node node) => [
        for (final child in node.children) ...[child, ..._walk(child)],
      ];

  Map<String, dynamic> _json(_Node node, {bool dlink = false}) => {
        'fs_id': node.fsId,
        'path': node.path,
        'server_filename': node.name,
        'size': node.isDir ? 0 : node.bytes.length,
        'server_mtime': node.mtime,
        'isdir': node.isDir ? 1 : 0,
        'category': node.isDir ? 0 : 2,
        if (dlink && !node.isDir)
          'dlink': '${endpoint.origin}/download/${node.fsId}',
      };

  void _send(HttpResponse response, Map<String, dynamic> json) {
    response.headers.contentType = ContentType.json;
    response.write(jsonEncode(json));
  }

  Future<void> _handle(HttpRequest request) async {
    final response = request.response;
    final path = request.uri.path;
    final query = request.uri.queryParameters;
    requests.add('${request.method} $path'
        '${request.uri.query.isEmpty ? '' : '?${request.uri.query}'}');
    try {
      final body = await request
          .fold<List<int>>(<int>[], (all, chunk) => all..addAll(chunk));
      if (path.startsWith('/download/') || path.startsWith('/cdn/')) {
        await _download(request, response, path);
        return;
      }
      if (request.headers.value(HttpHeaders.userAgentHeader) !=
          'pan.baidu.com') {
        _send(response, {'errno': 31326});
        return;
      }
      if (!validTokens.contains(query['access_token'])) {
        _send(response, {'errno': -6});
        return;
      }
      final method = query['method'];
      if (path == '/rest/2.0/xpan/nas' && method == 'uinfo') {
        _send(response, {
          'errno': 0,
          'baidu_name': name,
          'netdisk_name': name,
          'uk': uk,
          'vip_type': 0,
        });
      } else if (path == '/rest/2.0/xpan/file' && method == 'list') {
        final dir = _byAbsolute(query['dir']!);
        if (dir == null || !dir.isDir) {
          _send(response, {'errno': 31066});
          return;
        }
        final items = dir.children.map(_json).toList();
        final start = int.tryParse(query['start'] ?? '0') ?? 0;
        final limit = int.tryParse(query['limit'] ?? '1000') ?? 1000;
        _send(response, {
          'errno': 0,
          'list': items.skip(start).take(limit).toList(),
        });
      } else if (path == '/rest/2.0/xpan/multimedia' && method == 'listall') {
        final dir = _byAbsolute(query['path']!);
        if (dir == null) {
          _send(response, {'errno': 31066});
          return;
        }
        final items = _walk(dir).map(_json).toList();
        // 游标是不透明的字符串：这里是 `c<下标>`，客户端只能原样传回来。
        final cursor = query['start'] ?? '0';
        final start =
            cursor.startsWith('c') ? int.parse(cursor.substring(1)) : 0;
        final limit = int.tryParse(query['limit'] ?? '1000') ?? 1000;
        final page = items.skip(start).take(limit).toList();
        final next = start + page.length;
        _send(response, {
          'errno': 0,
          'has_more': next < items.length ? 1 : 0,
          if (next < items.length) 'cursor': 'c$next',
          'list': page,
        });
      } else if (path == '/rest/2.0/xpan/file' && method == 'meta') {
        final node = _byAbsolute(query['path']!);
        if (node == null) {
          _send(response, {'errno': 31066});
          return;
        }
        _send(response, {
          'errno': 0,
          'list': [_json(node, dlink: true)],
        });
      } else if (path == '/rest/2.0/xpan/multimedia' && method == 'filemetas') {
        final ids = (jsonDecode(query['fsids']!) as List).cast<int>().toSet();
        final nodes = _walk(_root).where((node) => ids.contains(node.fsId));
        _send(response, {
          'errno': 0,
          'list': [for (final node in nodes) _json(node, dlink: true)],
        });
      } else if (path == '/rest/2.0/xpan/file' &&
          method == 'create' &&
          request.method == 'POST') {
        if (createErrno != null) {
          _send(response, {'errno': createErrno});
          return;
        }
        final form = Uri.splitQueryString(utf8.decode(body));
        final target = form['path']!;
        if (_byAbsolute(target) != null) {
          _send(response, {'errno': -8});
          return;
        }
        final parent = _mkdir(_parentOf(target))!;
        final node = _Node(_nextId++, target, isDir: true);
        parent.children.add(node);
        _send(response,
            {'errno': 0, 'fs_id': node.fsId, 'path': target, 'status': 0});
      } else if (path == '/rest/2.0/pcs/file' && method == 'locateupload') {
        _send(response, {
          'error_code': 0,
          'host': endpoint.origin,
          'servers': [
            {'server': endpoint.origin}
          ],
          'bak_servers': [
            {'server': endpoint.origin}
          ],
          'expire': 60,
        });
      } else if (path == '/rest/2.0/pcs/file' &&
          method == 'upload' &&
          request.method == 'POST') {
        if (uploadError != null) {
          _send(response, {'error_code': uploadError});
          return;
        }
        final data = _filePart(
            request.headers.value(HttpHeaders.contentTypeHeader)!, body);
        final target = query['path']!;
        final parent = _mkdir(_parentOf(target))!;
        final existing = _byAbsolute(target);
        final node = existing ?? _Node(_nextId++, target, isDir: false);
        node.bytes = Uint8List.fromList(data);
        if (existing == null) parent.children.add(node);
        _send(response, {
          'ctime': node.mtime,
          'fs_id': node.fsId,
          'md5': 'md5',
          'mtime': node.mtime,
          'path': target,
          'size': data.length,
        });
      } else if (path == '/rest/2.0/xpan/file' &&
          method == 'filemanager' &&
          request.method == 'POST') {
        final form = Uri.splitQueryString(utf8.decode(body));
        final files = (jsonDecode(form['filelist']!) as List).cast<String>();
        final info = <Map<String, dynamic>>[];
        for (final file in files) {
          final node = deleteInfoErrno == null ? _byAbsolute(file) : null;
          if (node == null) {
            info.add({'errno': deleteInfoErrno ?? -9, 'path': file});
          } else {
            for (final owner in _walk(_root)) {
              owner.children.remove(node);
            }
            _root.children.remove(node);
            info.add({'errno': 0, 'path': file});
          }
        }
        _send(response, {'errno': 0, 'info': info, 'taskid': 1});
      } else {
        response.statusCode = 404;
        _send(response, {'errno': 2});
      }
    } finally {
      await response.close();
    }
  }

  _Node? _byAbsolute(String absolute) {
    if (absolute == _app) return _root;
    if (!absolute.startsWith('$_app/')) return null;
    return _find(absolute.substring(_app.length + 1));
  }

  /// 绝对路径的父目录（相对应用目录；应用目录的直接子级是 ''）。
  String _parentOf(String absolute) {
    final slash = absolute.lastIndexOf('/');
    return slash <= _app.length
        ? ''
        : absolute.substring(_app.length + 1, slash);
  }

  Future<void> _download(
      HttpRequest request, HttpResponse response, String path) async {
    final id = int.parse(path.substring(path.lastIndexOf('/') + 1));
    _Node? node;
    for (final candidate in _walk(_root)) {
      if (candidate.fsId == id) node = candidate;
    }
    if (node == null) {
      response.statusCode = 404;
      return;
    }
    if (path.startsWith('/download/') && redirectDownloads) {
      // 真接口 302 到的 CDN 地址自带签名；这里把查询串原样带过去。
      response.statusCode = HttpStatus.found;
      response.headers.set(HttpHeaders.locationHeader,
          '/cdn/$id${request.uri.query.isEmpty ? '' : '?${request.uri.query}'}');
      return;
    }
    // 和真接口一样：令牌不对时不给音频，回一个 JSON 错误体。downloadTokens
    // 非空时下载只认它（用来摆「接口认这个令牌、下载不认」的现场）。
    final token = request.uri.queryParameters['access_token'];
    if (!(downloadTokens.isEmpty
        ? validTokens.contains(token)
        : downloadTokens.contains(token))) {
      _send(response, {'errno': -6, 'errmsg': 'user not exists'});
      return;
    }
    if (expireDlinks > 0) {
      expireDlinks--;
      _send(response, {'errno': 31360, 'errmsg': 'dlink expired'});
      return;
    }
    response.headers.contentType = ContentType('application', 'octet-stream');
    final range = RegExp(r'^bytes=(\d*)-(\d*)$')
        .firstMatch(request.headers.value(HttpHeaders.rangeHeader) ?? '');
    if (range == null || ignoreRange) {
      response.add(node.bytes);
      return;
    }
    final from = int.tryParse(range.group(1)!) ?? 0;
    final to = range.group(2)!.isEmpty
        ? node.bytes.length - 1
        : int.tryParse(range.group(2)!)!;
    response.statusCode = 206;
    response.headers.set(
        HttpHeaders.contentRangeHeader, 'bytes $from-$to/${node.bytes.length}');
    response.add(node.bytes.sublist(from, to + 1));
  }

  /// 从 multipart 里取出 `file` 那一段的字节（文件名可以是中文，按字节找）。
  /// 每一段是 `--boundary\r\n头部\r\n\r\n内容\r\n`，最后一段只有 `--\r\n`。
  static List<int> _filePart(String contentType, List<int> body) {
    final boundary =
        RegExp('boundary="?([^";]+)"?').firstMatch(contentType)!.group(1)!;
    final marker = ascii.encode('--$boundary');
    final starts = <int>[];
    for (var i = 0; i + marker.length <= body.length; i++) {
      if (_startsWith(body, i, marker)) starts.add(i);
    }
    for (var n = 0; n < starts.length; n++) {
      var at = starts[n] + marker.length;
      final end = n + 1 < starts.length ? starts[n + 1] : body.length;
      if (at + 2 <= end && body[at] == 0x0d) at += 2;
      final headEnd = _indexOf(body.sublist(at, end), [0x0d, 0x0a, 0x0d, 0x0a]);
      if (headEnd == null) continue;
      final head =
          latin1.decode(body.sublist(at, at + headEnd), allowInvalid: true);
      if (!head.contains('name="file"')) continue;
      var dataEnd = end;
      if (body[dataEnd - 1] == 0x0a && body[dataEnd - 2] == 0x0d) dataEnd -= 2;
      return body.sublist(at + headEnd + 4, dataEnd);
    }
    throw StateError('multipart 里没有 file 段');
  }

  static bool _startsWith(List<int> bytes, int at, List<int> marker) {
    for (var i = 0; i < marker.length; i++) {
      if (bytes[at + i] != marker[i]) return false;
    }
    return true;
  }

  static int? _indexOf(List<int> bytes, List<int> pattern) {
    for (var i = 0; i + pattern.length <= bytes.length; i++) {
      if (_startsWith(bytes, i, pattern)) return i;
    }
    return null;
  }
}
