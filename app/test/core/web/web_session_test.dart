// design.md §23.3「配对」/ §23.4「网页入口怎么起来」：网页入口问「配对过没有」、
// 配对页提交配对码、解除配对这三步的分支。
//
// 一半用一个想回什么就回什么的传输层验分支，一半用 dart:io 的传输层对着真的
// 网页服务 + 真核心走一遍（没配对 → 配对 → 解除）。
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:yinxia/core/web/web_core_client.dart';
import 'package:yinxia/core/web/web_session.dart';
import 'package:yinxia/features/webservice/web_service.dart';

import '../../core_test_util.dart';
import '../../features/webservice/io_web_transport.dart';

/// 按顺序交出事先备好的响应的传输层，顺便记下发出去的请求。
class _ScriptedTransport implements WebTransport {
  _ScriptedTransport(this.responses);

  final List<WebHttpResponse> responses;
  final requests =
      <({String method, Uri uri, String? body, Map<String, String> headers})>[];

  @override
  Future<WebHttpResponse> request(String method, Uri uri,
      {Map<String, String> headers = const <String, String>{},
      String? body}) async {
    requests.add((method: method, uri: uri, body: body, headers: headers));
    return responses.removeAt(0);
  }

  @override
  Stream<WebStreamEvent> events(Uri uri) =>
      const Stream<WebStreamEvent>.empty();
}

/// 「这个请求发不出去」的占位：连接被拒、断网。读状态码就抛。
class _Unreachable implements WebHttpResponse {
  const _Unreachable();

  @override
  int get status => throw const SocketUnreachable();

  @override
  String get body => throw const SocketUnreachable();
}

class SocketUnreachable implements Exception {
  const SocketUnreachable();
}

final _base = Uri.parse('http://192.168.1.5:8730/index.html');

void main() {
  group('启动时问配对过没有', () {
    test('200 是配对过，401 是没配对，别的和连不上都算连不上', () async {
      final transport = _ScriptedTransport([
        const WebHttpResponse(200, '{"ok":true,"name":"浏览器"}'),
        const WebHttpResponse(
            401, '{"ok":false,"error":{"code":"unauthorized"}}'),
        const WebHttpResponse(404, 'Not found'),
        const _Unreachable(),
      ]);

      expect(await checkSession(transport, _base), WebStart.paired);
      expect(await checkSession(transport, _base), WebStart.unpaired);
      expect(await checkSession(transport, _base), WebStart.unreachable);
      expect(await checkSession(transport, _base), WebStart.unreachable);

      expect(transport.requests.first.method, 'GET');
      expect(transport.requests.first.uri.toString(),
          'http://192.168.1.5:8730/api/session');
    });
  });

  group('配对页提交配对码', () {
    test('POST /api/pair，带上配对码和这台浏览器的名字', () async {
      final transport = _ScriptedTransport([
        const WebHttpResponse(200, '{"ok":true,"name":"书房的平板"}'),
      ]);

      final outcome =
          await pairWithCode(transport, _base, '123456', name: '书房的平板');

      expect(outcome, PairOutcome.ok);
      final request = transport.requests.single;
      expect(request.method, 'POST');
      expect(request.uri.toString(), 'http://192.168.1.5:8730/api/pair');
      expect(request.headers['content-type'], 'application/json');
      expect(jsonDecode(request.body!), {'code': '123456', 'name': '书房的平板'});

      // 名字留空（或者只有空格）按「浏览器」算。
      await pairWithCode(transport, _base, '123456', name: '  ');
      expect(jsonDecode(transport.requests.last.body!),
          {'code': '123456', 'name': '浏览器'});
    });

    test('配对码不对、错得太多、别的失败按信封里的码分', () async {
      final transport = _ScriptedTransport([
        const WebHttpResponse(
            403,
            '{"ok":false,"error":{"code":"pairing_rejected",'
            '"message":"配对码不对或已过期"}}'),
        const WebHttpResponse(
            429,
            '{"ok":false,"error":{"code":"too_many_requests",'
            '"message":"配对码输错太多次，一分钟后再试"}}'),
        const WebHttpResponse(403, '<html>别的网页</html>'),
        const WebHttpResponse(500, '{}'),
        const _Unreachable(),
      ]);

      expect(
          await pairWithCode(transport, _base, '000000'), PairOutcome.rejected);
      expect(
          await pairWithCode(transport, _base, '000000'), PairOutcome.blocked);
      expect(
          await pairWithCode(transport, _base, '000000'), PairOutcome.failed);
      expect(
          await pairWithCode(transport, _base, '000000'), PairOutcome.failed);
      expect(
          await pairWithCode(transport, _base, '000000'), PairOutcome.failed);
    });

    test('配对码的形状是 6 位数字', () {
      expect(pairingCodePattern.hasMatch('123456'), isTrue);
      expect(pairingCodePattern.hasMatch('12345'), isFalse);
      expect(pairingCodePattern.hasMatch('1234567'), isFalse);
      expect(pairingCodePattern.hasMatch('12345a'), isFalse);
      expect(pairingCodePattern.hasMatch(' 123456'), isFalse);
    });
  });

  group('解除配对', () {
    test('发 POST /api/unpair；服务不在了也不抛', () async {
      final transport = _ScriptedTransport([
        const WebHttpResponse(200, '{"ok":true}'),
        const _Unreachable(),
      ]);

      await unpairBrowser(transport, _base);
      await unpairBrowser(transport, _base);

      expect(transport.requests.first.method, 'POST');
      expect(transport.requests.first.uri.toString(),
          'http://192.168.1.5:8730/api/unpair');
    });
  });

  group(
    '对着真的网页服务',
    skip: coreLibraryAvailable ? null : kNoCoreLibraryReason,
    () {
      test('没配对 → 输错一次 → 配对 → 认得出配对过 → 解除 → 又回到没配对', () async {
        final fixture = await CoreFixture.open();
        final service = WebService(
          core: fixture.core,
          dataDir: fixture.sub('web-data'),
          appVersion: '9.9.9',
          webRoot: fixture.sub('web'),
          audio: (_) async => null,
        );
        final port = await service.start(host: '127.0.0.1', port: 0);
        final transport = IoWebTransport();
        addTearDown(() async {
          await service.stop();
          transport.close();
        });
        final base = Uri.parse('http://127.0.0.1:$port/');

        expect(await checkSession(transport, base), WebStart.unpaired);

        expect(await pairWithCode(transport, base, '000000'),
            PairOutcome.rejected);

        final code = service.issuePairingCode();
        expect(await pairWithCode(transport, base, code), PairOutcome.ok);
        expect(await checkSession(transport, base), WebStart.paired);

        await unpairBrowser(transport, base);
        expect(await checkSession(transport, base), WebStart.unpaired);
      });
    },
  );
}
