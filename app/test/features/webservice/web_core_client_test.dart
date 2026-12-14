// design.md §23.2「WebCoreClient」：网页那一端的 CoreClient。
//
// 一半对着真的 WebService + 真核心跑（IoWebTransport），一半用一个假的传输层
// 验协议逻辑（401、重连之后补发事件）。
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:yinxia/core/core_client.dart';
import 'package:yinxia/core/ffi/core_methods.dart';
import 'package:yinxia/core/web/web_core_client.dart';
import 'package:yinxia/features/library/data/library_repository.dart';
import 'package:yinxia/features/webservice/web_service.dart';

import '../../core_test_util.dart';
import 'io_web_transport.dart';

/// 想发什么就发什么的传输层。
class _FakeTransport implements WebTransport {
  final requests =
      <({String method, Uri uri, String? body, Map<String, String> headers})>[];
  final responses = <WebHttpResponse>[];
  final controllers = <StreamController<WebStreamEvent>>[];

  @override
  Future<WebHttpResponse> request(String method, Uri uri,
      {Map<String, String> headers = const {}, String? body}) async {
    requests.add((method: method, uri: uri, body: body, headers: headers));
    return responses.removeAt(0);
  }

  @override
  Stream<WebStreamEvent> events(Uri uri) {
    final controller = StreamController<WebStreamEvent>();
    controllers.add(controller);
    return controller.stream;
  }
}

void main() {
  group('WebCoreClient 的协议', () {
    test('call 是 POST /api/call，回信封里的 data', () async {
      final transport = _FakeTransport()
        ..responses.add(const WebHttpResponse(
            200, '{"ok":true,"data":{"total":3,"items":[]}}'));
      final client = WebCoreClient(
          base: Uri.parse('http://192.168.1.5:8730/some/prefix?x=1'),
          transport: transport);

      final data =
          await client.call(CoreMethods.libraryTracksQuery, {'limit': 5});

      expect(data, {'total': 3, 'items': <Object>[]});
      final request = transport.requests.single;
      expect(request.method, 'POST');
      expect(request.uri.toString(), 'http://192.168.1.5:8730/api/call');
      expect(jsonDecode(request.body!), {
        'method': 'library.tracks.query',
        'args': {'limit': 5},
      });
      await client.dispose();
    });

    test('lyrics 是 GET /api/lyrics/{id}：200 解析，404 是没有歌词，401 抛会话没了', () async {
      final transport = _FakeTransport()
        ..responses.addAll(const [
          WebHttpResponse(
              200,
              '{"source":"sidecar","synced":true,'
              '"lines":[{"timeMs":0,"text":"你好"}]}'),
          WebHttpResponse(404,
              '{"ok":false,"error":{"code":"not_found","message":"没有这首歌"}}'),
          WebHttpResponse(401, '{"ok":false,"error":{"code":"unauthorized"}}'),
        ]);
      final client = WebCoreClient(
          base: Uri.parse('http://192.168.1.5:8730/'), transport: transport);

      final lyrics = await client.lyrics('a/b');
      final request = transport.requests.first;
      expect(request.method, 'GET');
      expect(
          request.uri.toString(), 'http://192.168.1.5:8730/api/lyrics/a%2Fb');
      expect(lyrics?.source, 'sidecar');
      expect(lyrics?.synced, isTrue);
      expect(lyrics?.lines.single.text, '你好');

      expect(await client.lyrics('nope'), isNull, reason: '404 = 没有歌词');
      await expectLater(
          client.lyrics('nope'), throwsA(isA<WebSessionException>()));
      await client.dispose();
    });

    test('服务拒绝的（403 + 信封）抛同一种 CoreException；401 抛 WebSessionException',
        () async {
      final transport = _FakeTransport()
        ..responses.add(const WebHttpResponse(403,
            '{"ok":false,"error":{"code":"method_not_allowed","message":"网页上不能调 library.addRoot"}}'))
        ..responses.add(const WebHttpResponse(401,
            '{"ok":false,"error":{"code":"unauthorized","message":"先配对"}}'))
        ..responses.add(const WebHttpResponse(502, 'Bad Gateway'));
      final client = WebCoreClient(
          base: Uri.parse('http://192.168.1.5:8730/'), transport: transport);

      await expectLater(
          client.call(CoreMethods.libraryAddRoot),
          throwsA(isA<CoreException>()
              .having((e) => e.code, 'code', CoreErrorCodes.methodNotAllowed)
              .having((e) => e.message, 'message', '网页上不能调 library.addRoot')));
      await expectLater(client.call(CoreMethods.appInfo),
          throwsA(isA<WebSessionException>()));
      await expectLater(
          client.call(CoreMethods.appInfo),
          throwsA(isA<CoreException>()
              .having((e) => e.code, 'code', CoreErrorCodes.network)));
      await client.dispose();
    });

    test('带了 Bearer 令牌就每次请求都带', () async {
      final transport = _FakeTransport()
        ..responses.add(const WebHttpResponse(200, '{"ok":true,"data":{}}'));
      final client = WebCoreClient(
          base: Uri.parse('http://192.168.1.5:8730/'),
          transport: transport,
          reconnectDelay: const Duration(days: 1))
        ..bearerToken = 'abc';

      await client.call(CoreMethods.appInfo);
      expect(transport.requests.single.headers['authorization'], 'Bearer abc');
      expect(transport.requests.single.headers['content-type'],
          'application/json');
      await client.dispose();
    });

    test('事件：第一次连上不补发；断线重连之后补发 library.changed 和 scan.done', () async {
      final transport = _FakeTransport();
      final client = WebCoreClient(
          base: Uri.parse('http://192.168.1.5:8730/'),
          transport: transport,
          reconnectDelay: const Duration(milliseconds: 20));
      final received = <CoreEvent>[];
      final done = Completer<void>();
      final subscription =
          client.events.listen(received.add, onDone: done.complete);

      // 第一次连上：一条事件。
      transport.controllers[0].add(const WebStreamConnected());
      transport.controllers[0].add(const WebStreamData(
          '{"type":"scan.progress","payload":{"type":"scan.progress","done":1}}'));
      await Future<void>.delayed(Duration.zero);
      expect(received.map((e) => e.type), ['scan.progress']);
      expect(received.single.payload['done'], 1);

      // 断了：传输层把流关掉，客户端等一会儿重连（拿到第二个控制器）。
      await transport.controllers[0].close();
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(transport.controllers, hasLength(2));
      transport.controllers[1].add(const WebStreamConnected());
      await Future<void>.delayed(Duration.zero);
      expect(received.skip(1).map((e) => e.type),
          [CoreEvents.libraryChanged, CoreEvents.scanDone]);
      expect(received.last.payload['synthetic'], isTrue);

      // 坏了的一条事件不该掐掉整条流。
      transport.controllers[1].add(const WebStreamData('not json'));
      transport.controllers[1].add(const WebStreamData(
          '{"type":"library.changed","payload":{"scope":"tracks"}}'));
      await Future<void>.delayed(Duration.zero);
      expect(received.last.type, CoreEvents.libraryChanged);
      expect(received.last.payload['scope'], 'tracks');

      // dispose 之后流结束，不再重连。
      await client.dispose();
      await done.future;
      await transport.controllers[1].close();
      await Future<void>.delayed(const Duration(milliseconds: 60));
      expect(transport.controllers, hasLength(2));
      await subscription.cancel();
    });
  });

  group('WebCoreClient 对着真的网页服务',
      skip: coreLibraryAvailable ? null : kNoCoreLibraryReason, () {
    test('配对之后能查曲库、取封面地址、收事件；解除之后 401', () async {
      final fixture = await CoreFixture.open();
      final music = fixture.sub('music');
      writeWav('$music/Ann/One/01.wav');
      File('$music/Ann/One/cover.png').writeAsBytesSync(kOnePixelPng);
      final repo = LibraryRepository(fixture.core);
      await repo.addRoot(music);
      await repo.startScan();
      await waitForScan(fixture.core);
      final trackId = (await repo.queryTracks()).items.single.id;

      final webRoot = fixture.sub('web');
      Directory(webRoot).createSync(recursive: true);
      final service = WebService(
        core: fixture.core,
        dataDir: fixture.sub('web-data'),
        appVersion: '9.9.9',
        webRoot: webRoot,
        audio: (id) async => null,
      );
      final port = await service.start(host: '127.0.0.1', port: 0);
      final transport = IoWebTransport();
      addTearDown(() async {
        await service.stop();
        transport.close();
      });
      final client = WebCoreClient(
          base: Uri.parse('http://127.0.0.1:$port/'), transport: transport);

      // 没配对：401。
      await expectLater(client.call(CoreMethods.appInfo),
          throwsA(isA<WebSessionException>()));
      final code = service.issuePairingCode();
      final paired = await transport.request(
          'POST', Uri.parse('http://127.0.0.1:$port/api/pair'),
          body: jsonEncode({'code': code, 'name': 'client test'}));
      expect(paired.status, 200);

      // 用网页那一端的 CoreClient 走一遍仓库层：和桌面上同一个仓库。
      final webRepo = LibraryRepository(client);
      expect((await webRepo.roots()).single.path, '');
      final page = await webRepo.queryTracks();
      expect(page.total, 1);
      final cover = await webRepo.coverPath(trackId, px: 160);
      expect(cover, 'http://127.0.0.1:$port/api/cover?trackId=$trackId&px=160');
      // 封面地址取得到图。浏览器里是 <img> 自己去取的，不经 WebCoreClient，
      // 所以这里也用普通的 HttpClient 取。
      final imageClient = HttpClient()..autoUncompress = false;
      addTearDown(() => imageClient.close(force: true));
      final imageRequest = await imageClient.getUrl(Uri.parse(cover!));
      imageRequest.headers.set(HttpHeaders.cookieHeader, transport.cookie!);
      final image = await imageRequest.close();
      expect(image.statusCode, HttpStatus.ok);
      // 要的是 160 像素那一档：核心重新编码过，只看是不是一张图。
      expect(image.headers.contentType?.mimeType, startsWith('image/'));
      expect(await image.fold<int>(0, (n, c) => n + c.length), greaterThan(0));

      // 歌词：服务端没有给回调时问核心；这首 WAV 没有歌词，回的是空的那一份。
      // 没有的曲目 404 → null。
      final lyrics = await client.lyrics(trackId);
      expect(lyrics?.isEmpty, isTrue);
      expect(await client.lyrics('no-such-track'), isNull);

      // 事件：SSE 那条流送来核心的事件。等传输层报「连上了」（响应头到了 =
      // 服务端已经订上核心的事件）再开扫描，不然可能赶在订阅前面。
      final first = Completer<CoreEvent>();
      final subscription = client.events.listen(first.complete);
      await transport.connected.stream.first
          .timeout(const Duration(seconds: 20));
      await repo.startScan();
      final event = await first.future.timeout(const Duration(seconds: 20));
      expect(
          event.type,
          anyOf(CoreEvents.scanProgress, CoreEvents.scanDone,
              CoreEvents.libraryChanged));
      await subscription.cancel();

      // 白名单外的：和桌面同一种异常。
      await expectLater(
          client.call(CoreMethods.libraryAddRoot),
          throwsA(isA<CoreException>()
              .having((e) => e.code, 'code', CoreErrorCodes.methodNotAllowed)));

      // 解除之后：会话没了。
      final token = transport.cookie!.split('=').last;
      await service.revokeClient(token);
      await expectLater(client.call(CoreMethods.appInfo),
          throwsA(isA<WebSessionException>()));
      await client.dispose();
    });
  });
}
