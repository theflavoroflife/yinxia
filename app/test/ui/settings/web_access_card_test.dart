// 设置页「网页访问」卡（design.md §23.3、§23.5；§23.8 第 7 步）：对着真的
// WebAccessController（回环地址、系统挑的端口）画，开关、配对码、出错的原因。
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:yinxia/config/app_config.dart';
import 'package:yinxia/config/providers.dart';
import 'package:yinxia/core/core_client.dart';
import 'package:yinxia/features/webservice/web_access_controller.dart';
import 'package:yinxia/features/webservice/web_access.dart'
    show startWebAccessOnLaunch, stopWebAccessOnQuit;
import 'package:yinxia/features/webservice/web_access_io.dart'
    show webAccessControllerProvider;
import 'package:yinxia/ui/settings/web_access_card_io.dart';

import '../../core_test_util.dart' show deleteTempDir;

/// 这里打的接口都不碰曲库；真有人调到核心就让它炸出来。
class _NoCore implements CoreClient {
  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnsupportedError('这条用例不该碰核心');
}

void main() {
  late Directory dir;
  late AppConfig config;
  var clock = DateTime(2026, 12, 14, 12);

  setUp(() {
    dir = Directory.systemTemp.createTempSync('yinxia_web_access_card_');
    config = AppConfig.forTesting();
    clock = DateTime(2026, 12, 14, 12);
  });

  tearDown(() {
    deleteTempDir(dir);
  });

  /// 网页文件目录里放一个 index.html；[port] 固定监听的端口（缺省系统挑）。
  String webRoot() {
    final root = '${dir.path}${Platform.pathSeparator}web';
    Directory(root).createSync(recursive: true);
    File('$root${Platform.pathSeparator}index.html')
        .writeAsStringSync('<!doctype html><title>音匣</title>');
    return root;
  }

  WebAccessController make({int? port}) => WebAccessController(
        core: () => _NoCore(),
        config: config,
        saveConfig: () async {},
        dataDir: () async => dir.path,
        webRoot: webRoot(),
        appVersion: '9.9.9',
        now: () => clock,
        host: '127.0.0.1',
        port: port,
      );

  Future<void> pumpCard(WidgetTester tester, WebAccessController controller,
      {int? port}) async {
    tester.view.physicalSize = const Size(900, 1400);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(ProviderScope(
      overrides: [
        appConfigProvider.overrideWithValue(config),
        webAccessControllerProvider.overrideWithValue(controller),
      ],
      child: const MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(child: WebAccessCard()),
        ),
      ),
    ));
    await tester.pump();
  }

  /// 只挂壳的那两个钩子（不画卡片）。
  Future<void> pumpHooks(WidgetTester tester, WebAccessController controller,
      {int? port}) async {
    await tester.pumpWidget(ProviderScope(
      overrides: [
        appConfigProvider.overrideWithValue(config),
        webAccessControllerProvider.overrideWithValue(controller),
      ],
      child: const MaterialApp(home: Scaffold(body: _HookHost())),
    ));
    await tester.pump();
  }

  /// 等控制器把服务开起来（真 IO，要在 runAsync 里）。
  Future<void> waitRunning(WidgetTester tester, WebAccessController c) async {
    await tester.runAsync(() async {
      final deadline = DateTime.now().add(const Duration(seconds: 10));
      while (!c.isRunning && c.problem == null) {
        if (DateTime.now().isAfter(deadline)) return;
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
    });
    await tester.pump();
  }

  testWidgets('开关关着时只有一行；打开之后服务真的开了，卡片上出现「已启动」和地址', (tester) async {
    final controller = make();
    addTearDown(controller.dispose);
    await pumpCard(tester, controller);
    expect(find.text('网页访问'), findsOneWidget);
    expect(find.text('出配对码'), findsNothing);
    expect(controller.isRunning, isFalse);

    await tester.runAsync(() async {
      await tester.tap(find.byType(Switch));
    });
    await waitRunning(tester, controller);
    expect(controller.enabled, isTrue);
    expect(controller.isRunning, isTrue);
    expect(find.textContaining('已启动（端口 ${controller.port}）'), findsOneWidget);
    expect(find.text('出配对码'), findsOneWidget);
    expect(find.textContaining('不要把这个端口开放到互联网'), findsOneWidget);

    // 关掉：服务停，下面那些行收起来。
    await tester.runAsync(() async {
      await tester.tap(find.byType(Switch));
      await Future<void>.delayed(const Duration(milliseconds: 100));
    });
    await tester.pump();
    expect(controller.isRunning, isFalse);
    expect(find.text('出配对码'), findsNothing);
  });

  testWidgets('配对码：点「出配对码」出现 6 位数字和倒计时，拨过有效期回到按钮', (tester) async {
    final controller = make();
    addTearDown(controller.dispose);
    await pumpCard(tester, controller);
    await tester.runAsync(() async {
      await controller.setEnabled(true);
    });
    await waitRunning(tester, controller);

    await tester.tap(find.text('出配对码'));
    await tester.pump();
    final code = controller.pairingCode!;
    expect(find.text('${code.substring(0, 3)} ${code.substring(3)}'),
        findsOneWidget);
    expect(find.textContaining('5:00 后失效'), findsOneWidget);
    expect(find.text('换一个'), findsOneWidget);

    // 每秒重画：拨钟 2 秒再走一次 ticker，倒计时跟着变。
    clock = clock.add(const Duration(seconds: 2));
    await tester.pump(const Duration(seconds: 1));
    expect(find.textContaining('4:58 后失效'), findsOneWidget);

    // 换一个：码变了，倒计时重置。
    await tester.tap(find.text('换一个'));
    await tester.pump();
    expect(controller.pairingCode, isNot(code));
    expect(find.textContaining('5:00 后失效'), findsOneWidget);

    // 过了有效期：回到「出配对码」。
    clock = clock.add(const Duration(minutes: 5));
    await tester.pump(const Duration(seconds: 1));
    expect(controller.pairingCode, isNull);
    expect(find.text('出配对码'), findsOneWidget);
    expect(find.text('换一个'), findsNothing);
  });

  testWidgets('端口被占：卡片上说出原因，服务没在跑', (tester) async {
    final blocker = await tester
        .runAsync(() => ServerSocket.bind(InternetAddress.loopbackIPv4, 0));
    addTearDown(() => blocker!.close());
    final controller = make(port: blocker!.port);
    addTearDown(controller.dispose);
    await pumpCard(tester, controller);
    await tester.runAsync(() async {
      await controller.setEnabled(true);
    });
    await tester.pump();
    expect(controller.isRunning, isFalse);
    expect(find.textContaining('端口 ${blocker.port}'), findsOneWidget);
    expect(find.textContaining('换一个端口，或者把开关关掉再打开'), findsOneWidget);
    expect(find.text('出配对码'), findsOneWidget);
    // 没在跑，按钮点不了。
    expect(
      tester
          .widget<TextButton>(find.widgetWithText(TextButton, '出配对码'))
          .onPressed,
      isNull,
    );
  });

  testWidgets('壳的启动钩子：配置里关着时什么都不做', (tester) async {
    final controller = make();
    addTearDown(controller.dispose);
    await pumpHooks(tester, controller);
    await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 200)));
    expect(controller.isRunning, isFalse);
    expect(controller.starting, isFalse);
  });

  testWidgets('壳的启动 / 退出钩子：配置里开着就在启动时监听，退出钩子把它收掉', (tester) async {
    config.webEnabled = true;
    final controller = make();
    addTearDown(controller.dispose);
    await pumpHooks(tester, controller);
    await waitRunning(tester, controller);
    expect(controller.isRunning, isTrue);

    await tester.runAsync(() async {
      await tester.tap(find.text('退出'));
      // 钩子是 fire-and-forget 的按钮回调：等它把服务停掉。
      final deadline = DateTime.now().add(const Duration(seconds: 10));
      while (controller.isRunning && DateTime.now().isBefore(deadline)) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
    });
    expect(controller.isRunning, isFalse);
  });
}

/// 只为了调壳那两个钩子的小部件：`initState` 里调启动钩子（和 app_shell 一样），
/// 一个按钮调退出钩子。
class _HookHost extends ConsumerStatefulWidget {
  const _HookHost();

  @override
  ConsumerState<_HookHost> createState() => _HookHostState();
}

class _HookHostState extends ConsumerState<_HookHost> {
  @override
  void initState() {
    super.initState();
    startWebAccessOnLaunch(ref);
  }

  @override
  Widget build(BuildContext context) => TextButton(
        onPressed: () => stopWebAccessOnQuit(ref),
        child: const Text('退出'),
      );
}
