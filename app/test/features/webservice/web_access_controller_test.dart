// design.md §23.5 / §23.8 第 7 步：网页访问的控制器对着真的 WebService 跑（回环
// 地址、系统挑的端口）。不需要核心库——这里打的都是不碰曲库的接口。
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:yinxia/config/app_config.dart';
import 'package:yinxia/core/core_client.dart';
import 'package:yinxia/features/webservice/web_access_controller.dart';

import '../../core_test_util.dart' show deleteTempDir;

/// 控制器开服务要一个 CoreClient，但这里打的接口都不碰曲库；真有人调到核心
/// 就让它炸出来。
class _NoCore implements CoreClient {
  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnsupportedError('这条用例不该碰核心');
}

void main() {
  late Directory dir;
  late AppConfig config;
  late List<String> saved;

  setUp(() {
    dir = Directory.systemTemp.createTempSync('yinxia_web_access_test_');
    config = AppConfig.forTesting();
    saved = <String>[];
  });

  tearDown(() {
    deleteTempDir(dir);
  });

  /// 一个控制器。[webFiles] 为 false 时网页文件目录里没有 index.html。
  WebAccessController make({
    bool webFiles = true,
    String? dataDir,
    int? port,
    DateTime Function()? now,
    Future<String?> Function()? resolveDataDir,
  }) {
    final webRoot = '${dir.path}${Platform.pathSeparator}web';
    Directory(webRoot).createSync(recursive: true);
    if (webFiles) {
      File('$webRoot${Platform.pathSeparator}index.html')
          .writeAsStringSync('<!doctype html><title>音匣</title>');
    }
    return WebAccessController(
      core: () => _NoCore(),
      config: config,
      saveConfig: () async {
        saved.add('web:${config.webEnabled}:${config.webPort}');
      },
      dataDir: resolveDataDir ?? () async => dataDir ?? dir.path,
      webRoot: webRoot,
      appVersion: '9.9.9',
      now: now,
      host: '127.0.0.1',
      port: port,
    );
  }

  /// 打一下健康检查，回状态码；连不上（端口关了）回 -1。
  Future<int> healthStatus(int port) async {
    final client = HttpClient()..autoUncompress = false;
    try {
      final request =
          await client.getUrl(Uri.parse('http://127.0.0.1:$port/api/health'));
      final response = await request.close();
      await response.drain<void>();
      return response.statusCode;
    } on Object {
      return -1;
    } finally {
      client.close(force: true);
    }
  }

  test('start：有网页文件就在回环地址上开起来，/api/health 通；stop 之后端口关了', () async {
    final controller = make();
    addTearDown(controller.dispose);
    var notified = 0;
    controller.addListener(() => notified++);

    await controller.start();
    expect(controller.isRunning, isTrue);
    expect(controller.problem, isNull);
    final port = controller.port!;
    expect(notified, greaterThanOrEqualTo(2)); // 「正在开」和「开好了」各一次
    expect(await healthStatus(port), HttpStatus.ok);

    await controller.stop();
    expect(controller.isRunning, isFalse);
    expect(controller.port, isNull);
    expect(await healthStatus(port), -1);
  });

  test('没有 index.html 不开，problem 说原因；再 start 还是开不了', () async {
    final controller = make(webFiles: false);
    addTearDown(controller.dispose);
    await controller.start();
    expect(controller.isRunning, isFalse);
    expect(controller.problem, contains('没有找到网页文件'));
    await controller.start();
    expect(controller.isRunning, isFalse);
  });

  test('数据目录还没准备好时不开，problem 说稍后再试', () async {
    final controller = make(resolveDataDir: () async => null);
    addTearDown(controller.dispose);
    await controller.start();
    expect(controller.isRunning, isFalse);
    expect(controller.problem, contains('数据目录'));
  });

  test('端口被占着：不开，problem 里说出端口和原因', () async {
    final blocker = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => blocker.close());
    final controller = make(port: blocker.port);
    addTearDown(controller.dispose);
    await controller.start();
    expect(controller.isRunning, isFalse);
    expect(controller.problem, contains('端口 ${blocker.port}'));
    // 同一个进程里再绑一次，Dart 自己先拦下（说的是 shared flag）；别的程序占着
    // 时是系统报的「地址已被占用」。两种都算「端口被占」。
    expect(controller.problem, anyOf(contains('占用'), contains('没法监听')));
  });

  test('setEnabled：写进配置并落盘；开就起服务，关就停', () async {
    final controller = make();
    addTearDown(controller.dispose);
    expect(config.webEnabled, isFalse);

    await controller.setEnabled(true);
    expect(config.webEnabled, isTrue);
    expect(saved, ['web:true:8730']);
    expect(controller.isRunning, isTrue);

    await controller.setEnabled(false);
    expect(config.webEnabled, isFalse);
    expect(saved.last, 'web:false:8730');
    expect(controller.isRunning, isFalse);
  });

  test('setPort：正在跑的时候换到新端口上重开；没在跑时只写配置', () async {
    final controller = make(port: 0);
    addTearDown(controller.dispose);
    await controller.start();
    final first = controller.port!;

    // port 固定成 0（系统挑），所以换端口后还是系统挑一个——只验「重开了、
    // 配置写对了、旧端口关了」。
    await controller.setPort(9000);
    expect(config.webPort, 9000);
    expect(controller.isRunning, isTrue);
    expect(controller.port, isNotNull);
    expect(await healthStatus(first), -1);
    expect(await healthStatus(controller.port!), HttpStatus.ok);

    await controller.stop();
    await controller.setPort(9001);
    expect(config.webPort, 9001);
    expect(controller.isRunning, isFalse);
  });

  test('配对码：出了之后 5 分钟内有效，过期读回 null；服务没在跑时出不了', () async {
    var clock = DateTime(2026, 12, 14, 12);
    final controller = make(port: 0, now: () => clock);
    addTearDown(controller.dispose);
    expect(controller.issuePairingCode(), isNull);

    await controller.start();
    final code = controller.issuePairingCode();
    expect(code, matches(RegExp(r'^\d{6}$')));
    expect(controller.pairingCode, code);
    expect(controller.pairingCodeExpiresAt, DateTime(2026, 12, 14, 12, 5));

    clock = clock.add(const Duration(minutes: 4, seconds: 59));
    expect(controller.pairingCode, code);
    clock = clock.add(const Duration(seconds: 1));
    expect(controller.pairingCode, isNull);
    expect(controller.pairingCodeExpiresAt, isNull);

    // 再出一个，前一个作废。
    final second = controller.issuePairingCode();
    expect(controller.pairingCode, second);
    // 停服务把码清掉。
    await controller.stop();
    expect(controller.pairingCode, isNull);
  });

  test('浏览器配对之后名单变了会通知；revoke 之后名单里没了', () async {
    final controller = make(port: 0);
    addTearDown(controller.dispose);
    await controller.start();
    expect(controller.clients, isEmpty);

    var notified = 0;
    controller.addListener(() => notified++);
    final code = controller.issuePairingCode()!;
    final client = HttpClient()..autoUncompress = false;
    final request = await client
        .postUrl(Uri.parse('http://127.0.0.1:${controller.port}/api/pair'));
    request.headers.contentType = ContentType.json;
    request.write(jsonEncode({'code': code, 'name': '客厅的平板'}));
    final response = await request.close();
    final text = await utf8.decoder.bind(response).join();
    client.close(force: true);
    expect(response.statusCode, HttpStatus.ok, reason: text);
    expect(notified, greaterThanOrEqualTo(1));
    expect(controller.clients.map((c) => c.name), ['客厅的平板']);

    await controller.revoke(controller.clients.single.token);
    expect(controller.clients, isEmpty);
  });

  test('局域网地址：列出来的都是 IPv4、没有回环', () async {
    final addresses = await lanIPv4Addresses();
    for (final address in addresses) {
      expect(InternetAddress.tryParse(address)?.type, InternetAddressType.IPv4);
      expect(InternetAddress(address).isLoopback, isFalse);
    }
  });

  test('缺省的网页文件目录在程序旁边', () {
    final root = defaultWebRoot();
    expect(root, endsWith('${Platform.pathSeparator}web'));
    expect(hasWebFilesIn(root), isFalse); // flutter_tester 旁边当然没有网页文件
  });
}
