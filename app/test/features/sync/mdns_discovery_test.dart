// mDNS 发现（features/sync/mdns_discovery.dart）：起一个假的 yinxiad 应答器（回环
// 地址上的 UDP 套接字，按 server/src/mdns.cpp 的格式回一条 PTR + SRV + TXT），
// 让真的发现函数去查它。多播那一跳由 yinxiad 自己的 C++ 用例验；这里验的是
// 报文构造 / 解析和「主机取数据报来源」这条规矩。
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:yinxia/features/sync/mdns_discovery.dart';

void _put16(BytesBuilder b, int v) => b.add([(v >> 8) & 0xff, v & 0xff]);

List<int> _nameBytes(String name) {
  final b = BytesBuilder();
  for (final label in name.split('.')) {
    final bytes = ascii.encode(label);
    b.add([bytes.length]);
    b.add(bytes);
  }
  b.add([0]);
  return b.takeBytes();
}

void _record(BytesBuilder b, String name, int type, int ttl, List<int> rdata) {
  b.add(_nameBytes(name));
  _put16(b, type);
  _put16(b, 1);
  b.add(
      [(ttl >> 24) & 0xff, (ttl >> 16) & 0xff, (ttl >> 8) & 0xff, ttl & 0xff]);
  _put16(b, rdata.length);
  b.add(rdata);
}

/// 按 yinxiad 的应答格式造一条：回显问题 + PTR / SRV / TXT。
Uint8List _response(int id,
    {String instance = 'yinxiad-a1b2c3d4',
    int port = 8720,
    String service = kSyncServiceName}) {
  final b = BytesBuilder();
  _put16(b, id);
  _put16(b, 0x8400);
  _put16(b, 1); // QD
  _put16(b, 3); // AN
  _put16(b, 0);
  _put16(b, 0);
  b.add(_nameBytes(service));
  _put16(b, 12);
  _put16(b, 1);
  _record(b, service, 12, 4500, _nameBytes('$instance.$service'));
  _record(b, '$instance.$service', 33, 120, [
    0,
    0,
    0,
    0,
    (port >> 8) & 0xff,
    port & 0xff,
    ..._nameBytes('yinxiad-a1b2c3d4.local')
  ]);
  final txt = BytesBuilder();
  for (final kv in [
    'name=客厅 NAS',
    'version=9.9.9',
    'port=$port',
    'tls=yes',
    'fp=AA:BB'
  ]) {
    final bytes = utf8.encode(kv);
    txt.add([bytes.length]);
    txt.add(bytes);
  }
  _record(b, '$instance.$service', 16, 4500, txt.takeBytes());
  return b.takeBytes();
}

/// 假应答器：收到查询就按格式回一条到发问的地址。
class _FakeResponder {
  _FakeResponder({this.respond = true});
  final bool respond;
  late RawDatagramSocket sock;
  late StreamSubscription<RawSocketEvent> sub;
  int queries = 0;

  Future<void> start() async {
    sock = await RawDatagramSocket.bind(InternetAddress.loopbackIPv4, 0,
        reuseAddress: true);
    sub = sock.listen((event) {
      final dg = sock.receive();
      if (dg == null) return;
      queries++;
      if (!respond || dg.data.length < 2) return;
      final id = (dg.data[0] << 8) | dg.data[1];
      sock.send(_response(id, port: 8720), dg.address, dg.port);
    });
  }

  void stop() {
    sub.cancel();
    sock.close();
  }
}

void main() {
  test('buildPtrQuery 是一条标准 PTR 查询', () {
    final q = buildPtrQuery('_yinxia._tcp.local', transactionId: 0x1234);
    expect(q.sublist(0, 12), [0x12, 0x34, 0, 0, 0, 1, 0, 0, 0, 0, 0, 0]);
    expect(q.sublist(12), [
      7, ...'_yinxia'.codeUnits, 4, ...'_tcp'.codeUnits, 5,
      ...'local'.codeUnits, 0, //
      0, 12, 0, 1,
    ]);
  });

  test('parseMdnsResponse：PTR / SRV / TXT 都认，主机取数据报来源', () {
    final s = parseMdnsResponse(_response(1), '192.168.1.20')!;
    expect(s.host, '192.168.1.20');
    expect(s.port, 8720);
    expect(s.name, '客厅 NAS');
    expect(s.version, '9.9.9');
    expect(s.tls, isTrue);
    expect(s.fingerprint, 'AA:BB');
    expect(s.id, 'a1b2c3d4');
    expect(s.baseUrl, 'https://192.168.1.20:8720');
    // 端口以 SRV 为准：SRV 说 9000 就是 9000（TXT 里的 port 只是备用）。
    final s2 = parseMdnsResponse(_response(1, port: 9000), '10.0.0.9')!;
    expect(s2.port, 9000);
    expect(s2.baseUrl, 'https://10.0.0.9:9000');
  });

  test('parseMdnsResponse：不是应答 / 不是我们的服务 → null', () {
    expect(parseMdnsResponse(Uint8List(8), 'x'), isNull);
    expect(parseMdnsResponse(buildPtrQuery('_yinxia._tcp.local'), 'x'), isNull);
    expect(parseMdnsResponse(_response(1, service: '_other._tcp.local'), 'x'),
        isNull);
    // 截断的应答
    final truncated = Uint8List.sublistView(_response(1), 0, 20);
    expect(parseMdnsResponse(Uint8List.fromList(truncated), 'x'), isNull);
  });

  test('discoverSyncServers 向假应答器发查询并收回答', () async {
    final responder = _FakeResponder();
    await responder.start();
    addTearDown(responder.stop);
    final found = await discoverSyncServers(
      group: '127.0.0.1',
      port: responder.sock.port,
      timeout: const Duration(milliseconds: 900),
    );
    expect(responder.queries, greaterThanOrEqualTo(1));
    expect(found, hasLength(1));
    expect(found.single.host, '127.0.0.1');
    expect(found.single.port, 8720);
    expect(found.single.name, '客厅 NAS');
  });

  test('discoverSyncServers 没人答就是空列表', () async {
    final silent = _FakeResponder(respond: false);
    await silent.start();
    addTearDown(silent.stop);
    final found = await discoverSyncServers(
      group: '127.0.0.1',
      port: silent.sock.port,
      timeout: const Duration(milliseconds: 400),
    );
    expect(silent.queries, greaterThanOrEqualTo(1));
    expect(found, isEmpty);
  });
}
