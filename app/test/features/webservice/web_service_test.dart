// design.md §23.2 / §23.3：网页服务对着**真核心**跑，从 HttpClient 那一头打。
// 绑在回环地址的临时端口上。
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:yinxia/core/core_client.dart';
import 'package:yinxia/core/ffi/core_methods.dart';
import 'package:yinxia/features/library/data/library_repository.dart';
import 'package:yinxia/features/webservice/web_service.dart';

import '../../core_test_util.dart';

/// 一个开好的服务 + 一个扫好的曲库（两首歌：一首带封面、一首不带）+ 发请求的
/// 辅助。[extraAudio] 在「带封面的那首 → 磁盘上的文件」之外再加映射。
class _Harness {
  _Harness(this.fixture, this.service, this.port);

  final CoreFixture fixture;
  final WebService service;
  final int port;
  final HttpClient client = HttpClient()..autoUncompress = false;

  /// 带封面的那首歌的 id。
  late final String trackId;

  static Future<_Harness> start({
    String? Function(String trackId)? extraAudio,
    LyricsLookup? lyrics,
    void Function(String method)? onWrite,
  }) async {
    final fixture = await CoreFixture.open();
    final music = fixture.sub('music');
    writeWav('$music/Ann/One/01.wav');
    File('$music/Ann/One/cover.png').writeAsBytesSync(kOnePixelPng);
    writeWav('$music/Ann/Two/01.wav');
    final repo = LibraryRepository(fixture.core);
    await repo.addRoot(music);
    await repo.startScan();
    await waitForScan(fixture.core);
    final page = await repo.queryTracks();
    final withCover = page.items.firstWhere((t) => t.path.contains('One'));

    final webRoot = fixture.sub('web');
    Directory(webRoot).createSync(recursive: true);
    File('$webRoot/index.html')
        .writeAsStringSync('<!doctype html><title>音匣</title>');
    File('$webRoot/main.dart.wasm').writeAsBytesSync(const [0, 97, 115, 109]);

    final service = WebService(
      core: fixture.core,
      dataDir: fixture.sub('web-data'),
      appVersion: '9.9.9',
      webRoot: webRoot,
      audio: (trackId) async =>
          extraAudio?.call(trackId) ??
          (trackId == withCover.id ? '$music/Ann/One/01.wav' : null),
      lyrics: lyrics,
      onWrite: onWrite,
    );
    final port = await service.start(host: '127.0.0.1', port: 0);
    final harness = _Harness(fixture, service, port)..trackId = withCover.id;
    addTearDown(() async {
      await service.stop();
      harness.client.close(force: true);
    });
    return harness;
  }

  Uri uri(String path) => Uri.parse('http://127.0.0.1:$port$path');

  Future<HttpClientResponse> send(
    String method,
    String path, {
    Object? body,
    String? cookie,
    String? bearer,
    String? range,
    String? origin,
    Map<String, String> headers = const <String, String>{},
    Stream<List<int>>? rawBody,
  }) async {
    final request = await client.openUrl(method, uri(path));
    if (cookie != null) request.headers.set(HttpHeaders.cookieHeader, cookie);
    if (bearer != null) {
      request.headers.set(HttpHeaders.authorizationHeader, 'Bearer $bearer');
    }
    if (range != null) request.headers.set(HttpHeaders.rangeHeader, range);
    if (origin != null) request.headers.set('origin', origin);
    headers.forEach(request.headers.set);
    if (body != null) {
      final bytes = utf8.encode(body is String ? body : jsonEncode(body));
      request.headers.contentType = ContentType.json;
      request.contentLength = bytes.length;
      request.add(bytes);
    }
    if (rawBody != null) {
      await request.addStream(rawBody);
    }
    return request.close();
  }

  static Future<Map<String, dynamic>> json(HttpClientResponse response) async =>
      jsonDecode(await utf8.decoder.bind(response).join())
          as Map<String, dynamic>;

  /// 配对一次，回 `cookie=值` 整串和令牌。
  Future<({String cookie, String token})> pair(
      {String name = 'test browser'}) async {
    final code = service.issuePairingCode();
    final response =
        await send('POST', '/api/pair', body: {'code': code, 'name': name});
    final text = await utf8.decoder.bind(response).join();
    expect(response.statusCode, HttpStatus.ok, reason: text);
    expect(jsonDecode(text), {'ok': true, 'name': name});
    final setCookie = response.headers.value(HttpHeaders.setCookieHeader)!;
    final cookie = setCookie.split(';').first;
    return (cookie: cookie, token: cookie.split('=').last);
  }
}

/// 一个假的本机媒体代理（§19.8.1）：只有 `remote-1` 这一首，支持单区间 Range。
class _FakeMediaProxy {
  _FakeMediaProxy._(this._server);

  final HttpServer _server;
  final Uint8List bytes =
      Uint8List.fromList(List.generate(1000, (i) => i % 251));

  static Future<_FakeMediaProxy> start() async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final proxy = _FakeMediaProxy._(server);
    server.listen((request) => proxy._serve(request));
    addTearDown(() => server.close(force: true));
    return proxy;
  }

  String url(String trackId) =>
      'http://127.0.0.1:${_server.port}/secret/t/$trackId';

  Future<void> _serve(HttpRequest request) async {
    final response = request.response;
    if (request.uri.pathSegments.last != 'remote-1') {
      response.statusCode = HttpStatus.notFound;
      await response.close();
      return;
    }
    final range = request.headers.value(HttpHeaders.rangeHeader);
    response.headers.set(HttpHeaders.acceptRangesHeader, 'bytes');
    response.headers.set(HttpHeaders.contentTypeHeader, 'audio/mpeg');
    var start = 0;
    var end = bytes.length - 1;
    if (range != null) {
      final match = RegExp(r'^bytes=(\d+)-(\d*)$').firstMatch(range);
      if (match == null) {
        response.statusCode = HttpStatus.requestedRangeNotSatisfiable;
        response.headers
            .set(HttpHeaders.contentRangeHeader, 'bytes */${bytes.length}');
        await response.close();
        return;
      }
      start = int.parse(match[1]!);
      end = match[2]!.isEmpty ? end : int.parse(match[2]!);
      response.statusCode = HttpStatus.partialContent;
    }
    response.headers.set(
        HttpHeaders.contentRangeHeader, 'bytes $start-$end/${bytes.length}');
    response.contentLength = end - start + 1;
    if (request.method != 'HEAD') response.add(bytes.sublist(start, end + 1));
    await response.close();
  }
}

void main() {
  group('网页服务', skip: coreLibraryAvailable ? null : kNoCoreLibraryReason, () {
    test('健康检查是公开的，不带曲库信息；响应头有两条保险', () async {
      final h = await _Harness.start();
      final response = await h.send('GET', '/api/health');
      expect(response.statusCode, HttpStatus.ok);
      expect(response.headers.value('referrer-policy'), 'no-referrer');
      expect(response.headers.value('x-content-type-options'), 'nosniff');
      expect(await _Harness.json(response),
          {'status': 'ok', 'name': '音匣', 'version': '9.9.9'});
    });

    test('网页文件没配对也照发，带 COOP / COEP 和 ETag；没有的文件 404，.. 不认', () async {
      final h = await _Harness.start();
      final index = await h.send('GET', '/');
      expect(index.statusCode, HttpStatus.ok);
      expect(index.headers.contentType?.mimeType, 'text/html');
      expect(index.headers.value('cross-origin-opener-policy'), 'same-origin');
      expect(
          index.headers.value('cross-origin-embedder-policy'), 'require-corp');
      expect(index.headers.value(HttpHeaders.cacheControlHeader), 'no-cache');
      expect(await utf8.decoder.bind(index).join(), contains('音匣'));

      final etag = index.headers.value(HttpHeaders.etagHeader)!;
      final cached = await h
          .send('GET', '/', headers: {HttpHeaders.ifNoneMatchHeader: etag});
      expect(cached.statusCode, HttpStatus.notModified);
      await cached.drain<void>();

      final wasm = await h.send('GET', '/main.dart.wasm');
      expect(wasm.headers.contentType?.mimeType, 'application/wasm');
      expect(await wasm.fold<int>(0, (n, chunk) => n + chunk.length), 4);

      final missing = await h.send('GET', '/nope.js');
      expect(missing.statusCode, HttpStatus.notFound);
      await missing.drain<void>();

      final traversal = await h.send('GET', '/..%2F..%2Fsecret.txt');
      expect(traversal.statusCode, HttpStatus.notFound);
      await traversal.drain<void>();

      final post = await h.send('POST', '/');
      expect(post.statusCode, HttpStatus.methodNotAllowed);
      await post.drain<void>();
    });

    test('没配对时 /api/* 一律 401，响应体是信封', () async {
      final h = await _Harness.start();
      final response = await h.send('GET', '/api/session');
      expect(response.statusCode, HttpStatus.unauthorized);
      final body = await _Harness.json(response);
      expect(body['ok'], isFalse);
      expect(body['error']['code'], 'unauthorized');
    });

    test('配对：错的码 403，对的发 HttpOnly + SameSite=Strict 的 cookie', () async {
      final h = await _Harness.start();
      h.service.issuePairingCode();

      final wrong = await h.send('POST', '/api/pair', body: {'code': '000000'});
      expect(wrong.statusCode, HttpStatus.forbidden);
      expect((await _Harness.json(wrong))['error']['code'], 'pairing_rejected');

      final noCode = await h.send('POST', '/api/pair', body: {'name': 'x'});
      expect(noCode.statusCode, HttpStatus.badRequest);
      await noCode.drain<void>();

      final notJson = await h.send('POST', '/api/pair', body: 'not json');
      expect(notJson.statusCode, HttpStatus.badRequest);
      await notJson.drain<void>();

      final response = await h.send('POST', '/api/pair', body: {
        'code': h.service.issuePairingCode(),
        'name': 'Chrome · Windows'
      });
      expect(response.statusCode, HttpStatus.ok);
      final setCookie = response.headers.value(HttpHeaders.setCookieHeader)!;
      expect(setCookie, startsWith('yx_session='));
      expect(setCookie, contains('HttpOnly'));
      expect(setCookie, contains('SameSite=Strict'));
      expect(setCookie, contains('Path=/'));
      expect(setCookie, isNot(contains('Secure')));
      expect(await _Harness.json(response),
          {'ok': true, 'name': 'Chrome · Windows'});
      // 名单落了盘。
      expect(h.service.clients.clients.single.name, 'Chrome · Windows');
      expect(
          File('${h.fixture.sub('web-data')}${Platform.pathSeparator}web-clients.json')
              .existsSync(),
          isTrue);
    });

    test('同一个地址连错 5 次之后 429', () async {
      final h = await _Harness.start();
      h.service.issuePairingCode();
      for (var i = 0; i < 5; i++) {
        final wrong =
            await h.send('POST', '/api/pair', body: {'code': '000000'});
        expect(wrong.statusCode, HttpStatus.forbidden);
        await wrong.drain<void>();
      }
      final blocked = await h.send('POST', '/api/pair',
          body: {'code': h.service.issuePairingCode()});
      expect(blocked.statusCode, HttpStatus.tooManyRequests);
      expect(
          (await _Harness.json(blocked))['error']['code'], 'too_many_requests');
    });

    test('会话：cookie 和 Bearer 都认；解除之后 401', () async {
      final h = await _Harness.start();
      final paired = await h.pair();

      final byCookie =
          await h.send('GET', '/api/session', cookie: paired.cookie);
      expect(
          await _Harness.json(byCookie), {'ok': true, 'name': 'test browser'});

      final byBearer =
          await h.send('GET', '/api/session', bearer: paired.token);
      expect(byBearer.statusCode, HttpStatus.ok);
      await byBearer.drain<void>();

      final unknown = await h.send('GET', '/api/session', bearer: 'deadbeef');
      expect(unknown.statusCode, HttpStatus.unauthorized);
      await unknown.drain<void>();

      final unpair = await h.send('POST', '/api/unpair', cookie: paired.cookie);
      expect(unpair.statusCode, HttpStatus.ok);
      final cleared = unpair.headers.value(HttpHeaders.setCookieHeader)!;
      expect(cleared, contains('Max-Age=0'));
      await unpair.drain<void>();
      expect(h.service.clients.clients, isEmpty);

      final after = await h.send('GET', '/api/session', cookie: paired.cookie);
      expect(after.statusCode, HttpStatus.unauthorized);
      await after.drain<void>();
    });

    test('改东西的请求必须同源：Origin 对不上 403，不带 Origin（curl）不拦', () async {
      final h = await _Harness.start();
      final paired = await h.pair();
      final call = {
        'method': CoreMethods.playlistCreate,
        'args': {'name': 'x'}
      };

      final crossSite = await h.send('POST', '/api/call',
          body: call, cookie: paired.cookie, origin: 'http://evil.example');
      expect(crossSite.statusCode, HttpStatus.forbidden);
      expect((await _Harness.json(crossSite))['error']['code'], 'forbidden');

      final sameOrigin = await h.send('POST', '/api/call',
          body: call,
          cookie: paired.cookie,
          origin: 'http://127.0.0.1:${h.port}');
      expect(sameOrigin.statusCode, HttpStatus.ok);
      final created = await _Harness.json(sameOrigin);
      expect(created['ok'], isTrue);
      // 写操作真的落到了电脑上那份库里。
      final playlists = await h.fixture.core.call(CoreMethods.playlistList);
      expect(playlists['items'], hasLength(1));
    });

    test('/api/call：放行的方法回核心的信封，三个方法的返回值被改过', () async {
      final h = await _Harness.start();
      final paired = await h.pair();
      Future<Map<String, dynamic>> call(
          String method, Map<String, dynamic> args) async {
        final response = await h.send('POST', '/api/call',
            body: {'method': method, 'args': args}, cookie: paired.cookie);
        expect(response.statusCode, HttpStatus.ok);
        return _Harness.json(response);
      }

      final info = await call(CoreMethods.appInfo, {});
      expect(info, {
        'ok': true,
        'data': {'name': 'yinxia', 'version': '9.9.9'}
      });

      final roots = await call(CoreMethods.libraryRoots, {});
      expect((roots['data']['items'] as List).single, isNot(contains('path')));

      final page = await call(CoreMethods.libraryTracksQuery, {});
      expect(page['data']['total'], 2);

      final cover =
          await call(CoreMethods.coverGet, {'trackId': h.trackId, 'px': 160});
      expect(cover['data']['path'],
          'http://127.0.0.1:${h.port}/api/cover?trackId=${h.trackId}&px=160');

      final id = (page['data']['items'] as List).first['id'] as String;
      final noCover = await call(CoreMethods.coverGet, {'trackId': id});
      // 两首歌都在 Ann 下，没有封面的那首借得到同目录……借不到时 path 是 null
      expect(noCover['ok'], isTrue);
    });

    test('/api/call：白名单外的 403 + method_not_allowed；核心报错是 200 + 信封；请求体不像话 400',
        () async {
      final h = await _Harness.start();
      final paired = await h.pair();

      final denied = await h.send('POST', '/api/call',
          body: {
            'method': CoreMethods.libraryAddRoot,
            'args': {'path': 'D:/'}
          },
          cookie: paired.cookie);
      expect(denied.statusCode, HttpStatus.forbidden);
      final deniedBody = await _Harness.json(denied);
      expect(deniedBody['error']['code'], CoreErrorCodes.methodNotAllowed);

      final badPx = await h.send('POST', '/api/call',
          body: {
            'method': CoreMethods.coverGet,
            'args': {'trackId': h.trackId, 'px': 123}
          },
          cookie: paired.cookie);
      expect(badPx.statusCode, HttpStatus.ok);
      final errorBody = await _Harness.json(badPx);
      expect(errorBody['ok'], isFalse);
      expect(errorBody['error']['code'], CoreErrorCodes.invalidArg);

      final notObject = await h.send('POST', '/api/call',
          body: '[1,2]', cookie: paired.cookie);
      expect(notObject.statusCode, HttpStatus.badRequest);
      await notObject.drain<void>();

      final noMethod = await h.send('POST', '/api/call',
          body: {'args': {}}, cookie: paired.cookie);
      expect(noMethod.statusCode, HttpStatus.badRequest);
      await noMethod.drain<void>();

      final wrongVerb = await h.send('GET', '/api/call', cookie: paired.cookie);
      expect(wrongVerb.statusCode, HttpStatus.methodNotAllowed);
      await wrongVerb.drain<void>();
    });

    test('/api/call：写方法成了才调 onWrite；读方法、白名单外的、核心报错的不调', () async {
      final writes = <String>[];
      final h = await _Harness.start(onWrite: writes.add);
      final paired = await h.pair();
      Future<void> call(String method, Map<String, dynamic> args) async {
        final response = await h.send('POST', '/api/call',
            body: {'method': method, 'args': args}, cookie: paired.cookie);
        await response.drain<void>();
      }

      await call(CoreMethods.appInfo, {});
      await call(CoreMethods.libraryTracksQuery, {});
      expect(writes, isEmpty, reason: '读方法不调');

      await call(CoreMethods.libraryAddRoot, {'path': 'D:/'});
      expect(writes, isEmpty, reason: '白名单外的不调');

      await call(CoreMethods.playlistRename, {'id': 'no-such', 'name': 'x'});
      expect(writes, isEmpty, reason: '核心报错的不调');

      await call(
          CoreMethods.favoriteSet, {'trackId': h.trackId, 'value': true});
      await call(CoreMethods.playlistCreate, {'name': '网页上建的'});
      expect(writes, [CoreMethods.favoriteSet, CoreMethods.playlistCreate]);
    });

    test('请求体超过 1 MB 回 413（对面收得到 413，不是连接被重置）', () async {
      final h = await _Harness.start();

      final response = await h.send('POST', '/api/pair',
          headers: {'content-type': 'application/json'},
          rawBody: Stream<List<int>>.value(Uint8List(kMaxBodyBytes + 1)));
      expect(response.statusCode, HttpStatus.requestEntityTooLarge);
      expect((await _Harness.json(response))['error']['code'], 'too_large');
    });

    test('事件流（SSE）：核心的事件一条一条推过去', () async {
      final h = await _Harness.start();
      final paired = await h.pair();
      final request = await h.client.openUrl('GET', h.uri('/api/events'));
      request.headers.set(HttpHeaders.cookieHeader, paired.cookie);
      final response = await request.close();
      expect(response.statusCode, HttpStatus.ok);
      expect(response.headers.contentType?.mimeType, 'text/event-stream');
      expect(
          response.headers.value(HttpHeaders.cacheControlHeader), 'no-store');

      // 响应头到了 = 服务已经订上核心的事件；这时再开一次扫描。
      await LibraryRepository(h.fixture.core).startScan();
      final lines =
          response.transform(utf8.decoder).transform(const LineSplitter());
      var sawDone = false;
      await for (final line in lines) {
        if (!line.startsWith('data:')) continue;
        final event = jsonDecode(line.substring(5)) as Map<String, dynamic>;
        if (event['type'] == CoreEvents.scanDone) {
          sawDone = true;
          break;
        }
      }
      expect(sawDone, isTrue);
    });

    test('浏览器断开事件流之后服务端退订；停服务时把开着的事件流都收掉', () async {
      final h = await _Harness.start();
      final paired = await h.pair();
      final browser = HttpClient()..autoUncompress = false;
      addTearDown(() => browser.close(force: true));

      Future<void> open(HttpClient from) async {
        final request = await from.openUrl('GET', h.uri('/api/events'));
        request.headers.set(HttpHeaders.cookieHeader, paired.cookie);
        final response = await request.close();
        expect(response.statusCode, HttpStatus.ok);
        // 第一行注释到了 = 服务端这一边的订阅已经挂上。之后一直听着：取消订阅
        // 等于把这条连接关了，这里要的是它开着。
        final first = Completer<void>();
        var seen = false;
        final lines = utf8.decoder
            .bind(response)
            .transform(const LineSplitter())
            .listen((_) {
          if (!seen) {
            seen = true;
            first.complete();
          }
          // 下面会从客户端这一头掐断连接：那时候这条流报错是意料之中。
        }, onError: (Object _) {});
        addTearDown(lines.cancel);
        await first.future.timeout(const Duration(seconds: 10));
      }

      Future<void> until(int count) async {
        final deadline = DateTime.now().add(const Duration(seconds: 10));
        while (h.service.openEventStreams != count) {
          if (DateTime.now().isAfter(deadline)) {
            fail('事件流条数没有变成 $count：${h.service.openEventStreams}');
          }
          await Future<void>.delayed(const Duration(milliseconds: 20));
        }
      }

      await open(browser);
      await open(browser);
      expect(h.service.openEventStreams, 2);

      // 关页面：浏览器那头把连接掐了。
      browser.close(force: true);
      await until(0);

      // 停服务：开着的那条也收掉。
      final other = HttpClient()..autoUncompress = false;
      addTearDown(() => other.close(force: true));
      await open(other);
      expect(h.service.openEventStreams, 1);
      await h.service.stop();
      await until(0);
    });

    test('事件流没配对也是 401', () async {
      final h = await _Harness.start();
      final response = await h.send('GET', '/api/events');
      expect(response.statusCode, HttpStatus.unauthorized);
      await response.drain<void>();
    });

    test('音频：整个文件 200、带 Range 206、越界 416、HEAD 只有头', () async {
      final h = await _Harness.start();
      final paired = await h.pair();
      final file = File(h.fixture.sub('music/Ann/One/01.wav'));
      final length = await file.length();
      final path = '/api/audio/${h.trackId}';

      final whole = await h.send('GET', path, cookie: paired.cookie);
      expect(whole.statusCode, HttpStatus.ok);
      expect(whole.headers.contentType?.mimeType, 'audio/wav');
      expect(whole.headers.value(HttpHeaders.acceptRangesHeader), 'bytes');
      expect(whole.contentLength, length);
      expect(await whole.fold<int>(0, (n, c) => n + c.length), length);

      final range = await h.send('GET', path,
          cookie: paired.cookie, range: 'bytes=100-199');
      expect(range.statusCode, HttpStatus.partialContent);
      expect(range.headers.value(HttpHeaders.contentRangeHeader),
          'bytes 100-199/$length');
      expect(range.contentLength, 100);
      final bytes =
          await range.fold<List<int>>(<int>[], (acc, c) => acc..addAll(c));
      final onDisk = await file
          .openRead(100, 200)
          .fold<List<int>>(<int>[], (acc, c) => acc..addAll(c));
      expect(bytes, onDisk);

      final suffix =
          await h.send('GET', path, cookie: paired.cookie, range: 'bytes=-10');
      expect(suffix.statusCode, HttpStatus.partialContent);
      expect(suffix.contentLength, 10);

      final openEnded = await h.send('GET', path,
          cookie: paired.cookie, range: 'bytes=${length - 5}-');
      expect(openEnded.statusCode, HttpStatus.partialContent);
      expect(openEnded.contentLength, 5);
      await openEnded.drain<void>();

      final tooFar = await h.send('GET', path,
          cookie: paired.cookie, range: 'bytes=99999999-');
      expect(tooFar.statusCode, HttpStatus.requestedRangeNotSatisfiable);
      expect(tooFar.headers.value(HttpHeaders.contentRangeHeader),
          'bytes */$length');
      await tooFar.drain<void>();

      final head = await h.send('HEAD', path, cookie: paired.cookie);
      expect(head.statusCode, HttpStatus.ok);
      expect(head.contentLength, length);
      expect(await head.fold<int>(0, (n, c) => n + c.length), 0);
    });

    test('音频：没有的曲目 404、文件不在了 410、上游连不上 502', () async {
      String? gonePath;
      int? closedPort;
      final h = await _Harness.start(
          extraAudio: (id) => switch (id) {
                'gone' => gonePath,
                'upstream-down' =>
                  'http://127.0.0.1:${closedPort ?? 1}/secret/t/upstream-down',
                _ => null,
              });
      final paired = await h.pair();
      gonePath = h.fixture.sub('music/Nope/01.wav');
      final closed = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      closedPort = closed.port;
      await closed.close(force: true);

      Future<Map<String, dynamic>> errorBody(String id) async {
        final response =
            await h.send('GET', '/api/audio/$id', cookie: paired.cookie);
        expect(response.headers.contentType?.mimeType, 'application/json');
        return _Harness.json(response);
      }

      final missing = await errorBody('no-such-track');
      expect(missing['error']['code'], CoreErrorCodes.notFound);

      final gone = await errorBody('gone');
      expect(gone['error']['code'], 'gone');

      final upstream = await errorBody('upstream-down');
      expect(upstream['error']['code'], 'bad_gateway');
    });

    test('音频：远程曲目经本机媒体代理，状态码和 Range 原样转过去', () async {
      final proxy = await _FakeMediaProxy.start();
      final h = await _Harness.start(
          extraAudio: (id) =>
              id == 'remote-1' || id == 'remote-2' ? proxy.url(id) : null);
      final paired = await h.pair();

      final whole =
          await h.send('GET', '/api/audio/remote-1', cookie: paired.cookie);
      expect(whole.statusCode, HttpStatus.ok);
      expect(whole.headers.contentType?.mimeType, 'audio/mpeg');
      expect(whole.contentLength, proxy.bytes.length);
      expect(
          await whole.fold<int>(0, (n, c) => n + c.length), proxy.bytes.length);

      final range = await h.send('GET', '/api/audio/remote-1',
          cookie: paired.cookie, range: 'bytes=500-599');
      expect(range.statusCode, HttpStatus.partialContent);
      expect(range.headers.value(HttpHeaders.contentRangeHeader),
          'bytes 500-599/${proxy.bytes.length}');
      expect(await range.fold<List<int>>(<int>[], (acc, c) => acc..addAll(c)),
          proxy.bytes.sublist(500, 600));

      final head = await h.send('HEAD', '/api/audio/remote-1',
          cookie: paired.cookie, range: 'bytes=0-9');
      expect(head.statusCode, HttpStatus.partialContent);
      expect(head.contentLength, 10);

      // 上游（媒体代理）回 404 且没有响应体：这里补一个信封。
      final missing =
          await h.send('GET', '/api/audio/remote-2', cookie: paired.cookie);
      expect(missing.statusCode, HttpStatus.notFound);
      expect((await _Harness.json(missing))['error']['code'],
          CoreErrorCodes.notFound);
    });

    test('封面：回图片文件，带一天的私有缓存；没有封面 404；参数不对 400', () async {
      final h = await _Harness.start();
      final paired = await h.pair();

      final image = await h.send('GET', '/api/cover?trackId=${h.trackId}',
          cookie: paired.cookie);
      expect(image.statusCode, HttpStatus.ok);
      expect(image.headers.contentType?.mimeType, 'image/png');
      expect(image.headers.value(HttpHeaders.cacheControlHeader),
          'private, max-age=86400');
      expect(await image.fold<List<int>>(<int>[], (acc, c) => acc..addAll(c)),
          kOnePixelPng.toList());

      final neither = await h.send('GET', '/api/cover', cookie: paired.cookie);
      expect(neither.statusCode, HttpStatus.badRequest);
      await neither.drain<void>();

      final unknown = await h.send('GET', '/api/cover?trackId=no-such-track',
          cookie: paired.cookie);
      expect(unknown.statusCode, HttpStatus.notFound);
      await unknown.drain<void>();
    });

    test('歌词：有回调就用回调的，回调说没有再问核心', () async {
      final h = await _Harness.start(
        lyrics: (id) async => id == 'with-lrc'
            ? {'source': 'lrc', 'synced': true, 'lines': <Object>[]}
            : null,
      );
      final paired = await h.pair();

      final fromLookup =
          await h.send('GET', '/api/lyrics/with-lrc', cookie: paired.cookie);
      expect(await _Harness.json(fromLookup),
          {'source': 'lrc', 'synced': true, 'lines': <Object>[]});

      final fromCore = await h.send('GET', '/api/lyrics/${h.trackId}',
          cookie: paired.cookie);
      expect(fromCore.statusCode, HttpStatus.ok);
      // 这首歌没有 .lrc：核心说「没有歌词」不是错误（source 为 null、行表为空）。
      expect(await _Harness.json(fromCore),
          {'source': null, 'synced': false, 'lines': <Object>[]});
    });

    test('stop 之后端口关掉、配对码作废；stop 之后还能再 start', () async {
      final h = await _Harness.start();
      final code = h.service.issuePairingCode();
      expect(code, matches(RegExp(r'^[1-9]\d{5}$')));
      expect(h.service.pairingCodeExpiresAt, isNotNull);

      await h.service.stop();
      expect(h.service.port, isNull);
      expect(h.service.pairingCodeExpiresAt, isNull);
      await expectLater(h.client.getUrl(h.uri('/api/health')),
          throwsA(isA<SocketException>()));

      final again = await h.service.start(host: '127.0.0.1', port: 0);
      final health = await (await h.client
              .getUrl(Uri.parse('http://127.0.0.1:$again/api/health')))
          .close();
      expect(health.statusCode, HttpStatus.ok);
      await health.drain<void>();
    });
  });
}
