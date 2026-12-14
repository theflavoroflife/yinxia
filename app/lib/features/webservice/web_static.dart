// design.md §23.2 / §23.3：网页文件（`flutter build web --wasm` 的产物，缺省放在
// 音匣目录下的 `web/`）。
//
// 没配对也照发（网页自己显示配对页）。按扩展名给 Content-Type，不提供目录列表，
// 路径里的 `..` 不认；带 COOP / COEP 两个头（§23.4「渲染器」）。缓存用
// 「no-cache + ETag」：每次都问一下，没变就 304——产物文件名不带哈希，这样
// 换了版本浏览器不会一直用旧的。
//
// 纯 Dart + dart:io。
import 'dart:io';

const _contentTypes = <String, String>{
  'html': 'text/html; charset=utf-8',
  'js': 'text/javascript; charset=utf-8',
  'mjs': 'text/javascript; charset=utf-8',
  'css': 'text/css; charset=utf-8',
  'json': 'application/json; charset=utf-8',
  'map': 'application/json; charset=utf-8',
  'txt': 'text/plain; charset=utf-8',
  'wasm': 'application/wasm',
  'png': 'image/png',
  'jpg': 'image/jpeg',
  'jpeg': 'image/jpeg',
  'gif': 'image/gif',
  'webp': 'image/webp',
  'svg': 'image/svg+xml',
  'ico': 'image/x-icon',
  'woff': 'font/woff',
  'woff2': 'font/woff2',
  'ttf': 'font/ttf',
  'otf': 'font/otf',
};

/// 从 [rootDir] 里找网页文件并发出去。
class WebStatic {
  WebStatic(this.rootDir);

  final String rootDir;

  /// 请求的路径对应哪个文件。`/` 是 `index.html`；带 `..`、反斜杠、盘符的路径
  /// 和目录都不认；文件不存在但路径看起来不像一个文件（没有扩展名，网页用了
  /// 路径式的地址）时也回 `index.html`。找不到回 null。
  File? resolve(Uri uri) {
    final segments = uri.pathSegments;
    if (segments.any(
        (s) => s == '..' || s == '.' || s.contains('\\') || s.contains(':'))) {
      return null;
    }
    final relative = segments.where((s) => s.isNotEmpty).join('/');
    var file =
        File(relative.isEmpty ? '$rootDir/index.html' : '$rootDir/$relative');
    if (file.existsSync() &&
        file.statSync().type == FileSystemEntityType.file) {
      return file;
    }
    if (!relative.contains('.')) {
      final index = File('$rootDir/index.html');
      if (index.existsSync()) return index;
    }
    return null;
  }

  /// 发网页文件。不是 GET / HEAD 回 405；找不到回 false（调用方回 404）。
  Future<bool> serve(HttpRequest request) async {
    final response = request.response;
    if (request.method != 'GET' && request.method != 'HEAD') {
      response.statusCode = HttpStatus.methodNotAllowed;
      response.headers.set(HttpHeaders.allowHeader, 'GET, HEAD');
      await response.close();
      return true;
    }
    final file = resolve(request.uri);
    if (file == null) return false;
    final stat = await file.stat();
    if (stat.type == FileSystemEntityType.notFound) return false;
    final etag = '"${stat.size}-${stat.modified.millisecondsSinceEpoch}"';
    response.headers.set(HttpHeaders.etagHeader, etag);
    response.headers.set(HttpHeaders.cacheControlHeader, 'no-cache');
    response.headers.set('Cross-Origin-Opener-Policy', 'same-origin');
    response.headers.set('Cross-Origin-Embedder-Policy', 'require-corp');
    final noneMatch = request.headers.value(HttpHeaders.ifNoneMatchHeader);
    if (noneMatch != null && noneMatch.contains(etag)) {
      response.statusCode = HttpStatus.notModified;
      await response.close();
      return true;
    }
    final dot = file.path.lastIndexOf('.');
    final ext = dot < 0 ? '' : file.path.substring(dot + 1).toLowerCase();
    response.headers.set(HttpHeaders.contentTypeHeader,
        _contentTypes[ext] ?? 'application/octet-stream');
    response.headers
        .set(HttpHeaders.lastModifiedHeader, HttpDate.format(stat.modified));
    response.contentLength = stat.size;
    if (request.method == 'HEAD' || stat.size == 0) {
      await response.close();
      return true;
    }
    await response.addStream(file.openRead());
    await response.close();
    return true;
  }
}
