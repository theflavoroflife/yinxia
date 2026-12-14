// design.md §23.3「会话」：web-clients.json 的读写。
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:yinxia/features/webservice/web_clients.dart';

void main() {
  late Directory dir;
  late String filePath;
  setUp(() {
    dir = Directory.systemTemp.createTempSync('yinxia_web_clients_test_');
    filePath = '${dir.path}${Platform.pathSeparator}web-clients.json';
  });
  tearDown(() => dir.deleteSync(recursive: true));

  test('add 落盘，重新 load 读得回来；令牌是 64 位十六进制', () async {
    var now = DateTime.fromMillisecondsSinceEpoch(5000);
    final store = WebClientStore(filePath: filePath, now: () => now);
    await store.load();
    now = DateTime.fromMillisecondsSinceEpoch(6000);
    final client = await store.add(name: '  Chrome · Windows  ');

    expect(client.token, matches(RegExp(r'^[0-9a-f]{64}$')));
    expect(client.name, 'Chrome · Windows');
    expect(client.pairedAt.millisecondsSinceEpoch, 6000);
    expect(client.lastSeenAt, client.pairedAt);

    final reloaded = WebClientStore(filePath: filePath);
    await reloaded.load();
    expect(reloaded.clients.single.token, client.token);
    expect(reloaded.clients.single.name, 'Chrome · Windows');
    expect(reloaded.find(client.token)?.pairedAt, client.pairedAt);

    // 落盘走的是临时文件 + 改名：临时文件不该留下。
    expect(File('$filePath.tmp').existsSync(), isFalse);
    expect(
        jsonDecode(File(filePath).readAsStringSync())['clients'], hasLength(1));
  });

  test('revoke 之后找不到，文件里也没了', () async {
    final store = WebClientStore(filePath: filePath);
    await store.load();
    final a = await store.add(name: 'a');
    final b = await store.add(name: 'b');
    expect(store.clients, hasLength(2));

    await store.revoke(a.token);
    expect(store.find(a.token), isNull);
    expect(store.find(b.token), isNotNull);
    expect(store.clients.map((c) => c.name), ['b']);

    final reloaded = WebClientStore(filePath: filePath);
    await reloaded.load();
    expect(reloaded.find(a.token), isNull);
  });

  test('文件不存在、内容坏了都当成空的；名字空的兜成「浏览器」', () async {
    final store = WebClientStore(filePath: filePath);
    await store.load();
    expect(store.clients, isEmpty);

    File(filePath).writeAsStringSync('{not json');
    await store.load();
    expect(store.clients, isEmpty);

    File(filePath).writeAsStringSync(
        '{"clients": [{"token": 5}, {"token": "ab", "name": "x", "pairedAt": 1}]}');
    await store.load();
    expect(store.clients.map((c) => c.token), ['ab']);

    final unnamed = await store.add(name: '   ');
    expect(unnamed.name, '浏览器');
  });

  test('touch 一分钟之内不重复落盘，过了才写', () async {
    var now = DateTime.fromMillisecondsSinceEpoch(0);
    final store = WebClientStore(filePath: filePath, now: () => now);
    await store.load();
    final client = await store.add(name: 'a');
    final savedAt = File(filePath).lastModifiedSync();

    now = DateTime.fromMillisecondsSinceEpoch(30 * 1000);
    await store.touch(client);
    expect(client.lastSeenAt, now);
    expect(File(filePath).lastModifiedSync(), savedAt);

    now = DateTime.fromMillisecondsSinceEpoch(61 * 1000);
    await store.touch(client);
    final stored = jsonDecode(File(filePath).readAsStringSync())['clients']
        .single as Map<String, dynamic>;
    expect(stored['lastSeenAt'], 61 * 1000);
  });
}
