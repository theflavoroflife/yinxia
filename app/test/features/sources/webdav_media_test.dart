// design.md §19.17：用真实回环 HTTP 验证适配器和媒体代理。
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:yinxia/features/sources/media_proxy.dart';
import 'package:yinxia/features/sources/root_uri.dart';
import 'package:yinxia/features/sources/storage_provider.dart';
import 'package:yinxia/features/sources/webdav_provider.dart';

void main() {
  late HttpServer server;
  late WebDavProvider dav;
  late HttpClient client;
  late Uri base;
  late List<String> methods;
  late bool fail;
  late bool ignoreRange;
  late bool digest;
  late bool limited;
  const audio = [0, 1, 2, 3, 4, 5];

  setUp(() async {
    methods = [];
    fail = ignoreRange = digest = limited = false;
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    base = webDavBase('http://127.0.0.1:${server.port}/dav');
    dav = WebDavProvider(
        base: base,
        username: 'u',
        password: 'p',
        allowCleartext: true,
        requestsPerSec: 1000);
    client = HttpClient();
    server.listen((request) async {
      methods.add(request.method);
      await request.drain<void>();
      final reply = request.response;
      final auth = request.headers.value(HttpHeaders.authorizationHeader);
      if (auth == null) {
        reply.statusCode = 401;
        reply.headers.set(
            HttpHeaders.wwwAuthenticateHeader,
            digest
                ? 'Digest realm="NAS", nonce="123", qop="auth", algorithm=SHA-256'
                : 'Basic realm="NAS"');
      } else if (fail) {
        reply.statusCode = 503;
      } else if (limited) {
        limited = false;
        reply.statusCode = 429;
        reply.headers.set('retry-after', '0');
      } else if (request.method == 'PROPFIND') {
        if (digest) {
          expect(auth, startsWith('Digest '));
          expect(auth, contains('uri="/dav/"'));
          expect(auth, contains('algorithm=SHA-256'));
        } else {
          expect(auth, 'Basic dTpw');
        }
        reply.statusCode = 207;
        reply.headers.contentType =
            ContentType('application', 'xml', charset: 'utf-8');
        reply.write('''<D:multistatus xmlns:D="DAV:">
<D:response><D:href>/dav/</D:href><D:propstat><D:prop>
<D:resourcetype><D:collection/></D:resourcetype></D:prop>
<D:status>HTTP/1.1 200 OK</D:status></D:propstat></D:response>
<D:response><D:href>/dav/%E9%9F%B3%E4%B9%90.mp3</D:href><D:propstat><D:prop>
<D:resourcetype/><D:getcontentlength>6</D:getcontentlength>
</D:prop><D:status>HTTP/1.1 200 OK</D:status></D:propstat></D:response>
</D:multistatus>''');
      } else if (request.method == 'GET') {
        final range = request.headers.value(HttpHeaders.rangeHeader);
        if (range == null || ignoreRange) {
          reply.contentLength = audio.length;
          reply.add(audio);
        } else {
          final match = RegExp(r'^bytes=(\d+)-(\d+)$').firstMatch(range)!;
          final start = int.parse(match[1]!);
          final end = int.parse(match[2]!);
          reply.statusCode = 206;
          reply.headers
              .set(HttpHeaders.contentRangeHeader, 'bytes $start-$end/6');
          reply.contentLength = end - start + 1;
          reply.add(audio.sublist(start, end + 1));
        }
      } else {
        reply.statusCode = 201;
      }
      await reply.close();
    });
  });

  tearDown(() async {
    client.close(force: true);
    dav.close();
    await server.close(force: true);
  });

  test('WebDAV 读取中文路径、限流错误、区间和忽略 Range 的服务', () async {
    await dav.ensureAuthorized();
    final files = await dav.list('');
    final file = files.single;
    expect(file.path, '音乐.mp3');
    expect(
        webDavRootUri(base, '专辑 #1'), endsWith('/%E4%B8%93%E8%BE%91%20%231'));
    expect(
        () => webDavBase('https://user:pass@nas.test/'), throwsFormatException);
    limited = true;
    expect((await dav.list('')).single.path, file.path);
    expect(methods.where((method) => method == 'PROPFIND').length, 5);
    expect(await dav.readRange(file, 2, 3), [2, 3, 4]);
    ignoreRange = true;
    expect(await dav.readRange(file, 2, 2), [2, 3]);
    expect(dav.caps.rangeRead, isFalse);
    await dav.writeFile('消息.bin', Uint8List.fromList(audio));
    expect(methods.sublist(methods.length - 2), ['PUT', 'MOVE']);
  });

  test('WebDAV 支持 SHA-256 Digest 挑战', () async {
    digest = true;
    await dav.ensureAuthorized();
    expect(methods, ['PROPFIND', 'PROPFIND']);
  });

  test('代理支持 HEAD、单区间、拒绝多区间及回传上游失败', () async {
    final file = (await dav.list('')).single;
    final proxy = MediaProxy(
        (id) async => id == 'track' ? (file: file, provider: dav) : null);
    addTearDown(proxy.close);
    final url = Uri.parse(await proxy.urlFor('track'));
    Future<HttpClientResponse> request(String method,
        [String? range, Uri? uri]) async {
      final request = await client.openUrl(method, uri ?? url);
      if (range != null) request.headers.set(HttpHeaders.rangeHeader, range);
      return request.close();
    }

    var reply = await request('HEAD');
    expect(reply.statusCode, 200);
    expect(reply.contentLength, 6);
    expect(await reply.toList(), isEmpty);
    expect(methods.contains('GET'), isFalse);
    reply = await request('GET', 'bytes=-2');
    expect(reply.statusCode, 206);
    expect(reply.headers.value(HttpHeaders.contentRangeHeader), 'bytes 4-5/6');
    expect(await reply.expand((chunk) => chunk).toList(), [4, 5]);
    reply = await request('GET', 'bytes=0-1,3-4');
    expect(reply.statusCode, 416);
    await reply.drain<void>();
    reply = await request('GET', null, url.replace(path: '/wrong/t/track'));
    expect(reply.statusCode, 404);
    await reply.drain<void>();
    fail = true;
    reply = await request('GET');
    expect(reply.statusCode, 502);
    expect(await utf8.decoder.bind(reply).join(), isEmpty);
  });

  test('播放器断开连接后代理取消上游数据流', () async {
    final source = _StreamingSource();
    addTearDown(source.close);
    final proxy =
        MediaProxy((_) async => (file: source.file, provider: source));
    addTearDown(proxy.close);
    final url = Uri.parse(await proxy.urlFor('stream'));
    final socket = await Socket.connect(url.host, url.port);
    addTearDown(socket.destroy);
    socket.write('GET ${url.path} HTTP/1.1\r\nHost: ${url.authority}\r\n\r\n');
    await socket.first;
    socket.destroy();
    await source.cancelled.future.timeout(const Duration(seconds: 5));
  });
}

class _StreamingSource extends WebDavProvider {
  _StreamingSource()
      : super(
            base: Uri.parse('https://nas.test/'),
            username: '',
            password: '',
            allowCleartext: false);

  final file =
      const RemoteEntry('stream.mp3', size: 64 * 1024 * 1024, mtimeSec: 0);
  final cancelled = Completer<void>();

  @override
  Future<RemoteBody> openRead(RemoteEntry file,
      {int? start, int? endInclusive}) async {
    final chunk = Uint8List(64 * 1024);
    final controller = StreamController<List<int>>();
    final timer = Timer.periodic(
        const Duration(milliseconds: 5), (_) => controller.add(chunk));
    controller.onCancel = () {
      timer.cancel();
      cancelled.complete();
    };
    return RemoteBody(controller.stream);
  }
}
