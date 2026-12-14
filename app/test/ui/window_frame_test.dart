// 自绘标题栏的 Flutter 一半（design.md §7.1 落地注）：右上角的窗口按钮、
// 顶栏上「留给自己点」的区域登记、和原生的协议。原生那一半（runner/window_frame.cpp）
// 没法在用例里跑，只有真窗口能验——脚本 tool/window_frame_check.ps1，
// 交互（拖动、双击、右键菜单）在 handoff.md 的验收清单里。
import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:yinxia/config/app_config_file.dart';
import 'package:yinxia/config/providers.dart' show appConfigProvider;
import 'package:yinxia/platform/desktop_host.dart';
import 'package:yinxia/ui/playback/player_bar.dart' show openPlayerPage;
import 'package:yinxia/ui/shell/top_bar.dart';
import 'package:yinxia/ui/shell/window_frame.dart';
import 'package:yinxia/ui/theme/theme.dart';

import '../core_test_util.dart' show deleteTempDir;
import '../fake_desktop_host.dart';
import '../fake_player.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  Future<void> pumpBar(WidgetTester tester, FakeDesktopHost host,
      {required bool frame}) async {
    tester.view.physicalSize = const Size(1000, 200);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    addTearDown(host.close);
    await tester.pumpWidget(ProviderScope(
      overrides: [
        desktopHostProvider.overrideWithValue(host),
        windowFrameProvider.overrideWith((ref) => frame),
      ],
      child: MaterialApp(
        theme: buildYxLightTheme(),
        home: Scaffold(
          body: Align(
            alignment: Alignment.topCenter,
            child: YxTopBar(
              searchController: TextEditingController(),
              onSearchChanged: (_) {},
              onSettings: () {},
              captionRegions: CaptionRegions(
                send: (rects) => unawaited(host.setCaptionRegions(
                    height: YxShell.topBarHeight, exclusions: rects)),
              ),
            ),
          ),
        ),
      ),
    ));
    // 量位置在帧后回调里：多泵一帧才报得上去。
    await tester.pump();
    await tester.pump();
  }

  group('窗口按钮', () {
    testWidgets('三个按钮各调各的原生方法', (tester) async {
      final host = FakeDesktopHost();
      await pumpBar(tester, host, frame: true);

      await tester.tap(find.byTooltip('最小化'));
      await tester.pump();
      await tester.tap(find.byTooltip('最大化'));
      await tester.pump();
      await tester.tap(find.byTooltip('关闭窗口'));
      await tester.pump();

      expect(
          host.calls.map((c) => c.$1),
          containsAll(
              ['minimizeWindow', 'toggleMaximizeWindow', 'closeWindow']));
    });

    testWidgets('窗口最大化后中间的按钮变成「还原」', (tester) async {
      final host = FakeDesktopHost();
      await pumpBar(tester, host, frame: true);
      expect(find.byTooltip('最大化'), findsOneWidget);
      expect(find.byTooltip('还原'), findsNothing);

      // 换一个 ProviderScope（override 数量变了，不能原地改）。
      await tester.pumpWidget(ProviderScope(
        key: UniqueKey(),
        overrides: [
          desktopHostProvider.overrideWithValue(host),
          windowFrameProvider.overrideWith((ref) => true),
          windowMaximizedProvider.overrideWith((ref) => true),
        ],
        child: MaterialApp(
          theme: buildYxLightTheme(),
          home: const Scaffold(body: WindowButtons()),
        ),
      ));
      expect(find.byTooltip('还原'), findsOneWidget);
      expect(find.byTooltip('最大化'), findsNothing);
    });
  });

  group('顶栏上留给自己点的区域', () {
    testWidgets('ExcludeFromCaption 报自己的位置；没变不重发，拆掉时撤回', (tester) async {
      final sent = <List<Rect>>[];
      final regions = CaptionRegions(send: sent.add);
      Widget page(Widget child) => MaterialApp(
            home: Scaffold(
              body: Align(alignment: Alignment.topLeft, child: child),
            ),
          );
      await tester.pumpWidget(page(ExcludeFromCaption(
        regions: regions,
        child: const SizedBox(width: 120, height: 30),
      )));
      await tester.pump();
      await tester.pump();
      expect(sent, [
        [const Rect.fromLTWH(0, 0, 120, 30)]
      ]);

      // 原地重建（同一个 widget 位置，位置没变）：不再发。
      await tester.pumpWidget(page(ExcludeFromCaption(
        regions: regions,
        child: const SizedBox(width: 120, height: 30),
      )));
      await tester.pump();
      await tester.pump();
      expect(sent, hasLength(1));

      // 拆掉：登记处报一次空表，原生就知道整条顶栏都能拖了。
      await tester.pumpWidget(page(const SizedBox()));
      await tester.pump();
      expect(sent.last, isEmpty);
    });

    testWidgets('顶栏：自绘标题栏生效时多出窗口按钮，搜索框和右侧按钮都登记在案', (tester) async {
      final host = FakeDesktopHost();
      await pumpBar(tester, host, frame: true);
      expect(find.byTooltip('关闭窗口'), findsOneWidget);

      final rects = host.captionRegions;
      // 三块：搜索框（320 宽）、主题 + 设置、窗口按钮（三个 46 宽，贴着右边）。
      expect(rects, hasLength(3));
      final search = rects.singleWhere((r) => r[2] - r[0] == 320);
      expect(search[0], 20); // 左边距
      final buttons = rects.singleWhere((r) => r[2] - r[0] == 3 * 46);
      expect(buttons[2], 1000); // 贴着窗口右边缘
      expect(buttons[3], YxShell.topBarHeight); // 和顶栏等高
    });

    testWidgets('顶栏：自绘标题栏没生效时没有窗口按钮', (tester) async {
      final host = FakeDesktopHost();
      await pumpBar(tester, host, frame: false);
      expect(find.byTooltip('关闭窗口'), findsNothing);
      expect(find.byTooltip('设置'), findsOneWidget);
    });
  });

  group('和原生的协议', () {
    const channel = MethodChannel('yinxia/desktop');

    test('setWindowFrame：原生回什么就是什么；没有原生端是 false', () async {
      final calls = <MethodCall>[];
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      Object? reply = true;
      messenger.setMockMethodCallHandler(channel, (call) async {
        calls.add(call);
        return reply;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));

      final host = DesktopHost();
      expect(await host.setWindowFrame(true), isTrue);
      expect(calls.single.method, 'setWindowFrame');
      expect(calls.single.arguments, {'enabled': true});

      reply = false; // 这个平台 / 这台机器没有自绘标题栏
      expect(await host.setWindowFrame(false), isFalse);

      // 一个区域都没登记、高度 56：照发（原生据此把整条顶栏当拖动区）。
      await host.setCaptionRegions(
          height: 56, exclusions: const [Rect.fromLTRB(1, 2, 3, 4)]);
      expect(calls.last.method, 'setCaptionRegions');
      expect(calls.last.arguments, {
        'height': 56.0,
        'exclusions': [
          [1.0, 2.0, 3.0, 4.0]
        ],
      });
    });

    test('没有原生端：setWindowFrame 是 false，窗口按钮的调用被吞掉', () async {
      final host = DesktopHost();
      expect(await host.setWindowFrame(true), isFalse);
      await host.minimizeWindow(); // MissingPluginException，不抛。
    });

    test('windowMaximized 事件进流', () async {
      final host = DesktopHost();
      final events = <bool>[];
      final sub = host.windowMaximized.listen(events.add);
      addTearDown(sub.cancel);

      // 原生那边 channel->InvokeMethod 过来的消息。
      ServicesBinding.instance.channelBuffers.push(
          'yinxia/desktop',
          const StandardMethodCodec()
              .encodeMethodCall(const MethodCall('windowMaximized', true)),
          (_) {});
      await Future<void>.delayed(Duration.zero);
      expect(events, [true]);
    });
  });

  test('config：desktop.customTitleBar 缺省开，开关都落盘读得回来', () async {
    final dir = Directory.systemTemp.createTempSync('yx_titlebar_');
    addTearDown(() => deleteTempDir(dir));
    expect((await loadAppConfig(dir.path)).desktopCustomTitleBar, isTrue);

    final config = await loadAppConfig(dir.path);
    config.desktopCustomTitleBar = false;
    await config.save();
    expect((await loadAppConfig(dir.path)).desktopCustomTitleBar, isFalse);

    config.desktopCustomTitleBar = true;
    await config.save();
    expect((await loadAppConfig(dir.path)).desktopCustomTitleBar, isTrue);
  });

  test('windowFrameProvider 的初值取设置：开着的话窗口按钮从第一帧就在', () async {
    final dir = Directory.systemTemp.createTempSync('yx_titlebar_');
    addTearDown(() => deleteTempDir(dir));
    final config = await loadAppConfig(dir.path);

    final container = ProviderContainer(
      overrides: [appConfigProvider.overrideWithValue(config)],
    );
    addTearDown(container.dispose);
    expect(container.read(windowFrameProvider), isTrue);

    // 配置对象是原地改的，不会通知 provider；关掉之后新起的一个容器读到 false
    // （真 App 里改设置走 syncWindowFrame，直接写 provider 的 state）。
    config.desktopCustomTitleBar = false;
    final off = ProviderContainer(
      overrides: [appConfigProvider.overrideWithValue(config)],
    );
    addTearDown(off.dispose);
    expect(off.read(windowFrameProvider), isFalse);
  });

  group('上面盖着别的页面时，顶栏整条让出来', () {
    Future<void> pumpApp(
        WidgetTester tester, FakeDesktopHost host, bool frame) async {
      await tester.pumpWidget(ProviderScope(
        overrides: [
          desktopHostProvider.overrideWithValue(host),
          windowFrameProvider.overrideWith((ref) => frame),
        ],
        child: Consumer(
          builder: (context, ref, _) => MaterialApp(
            // 和 ui/app.dart 的 YinxiaApp 一个接法。
            navigatorObservers: [RouteDepthObserver(ref)],
            builder: (context, child) => CaptionStripGuard(child: child!),
            home: Builder(
              builder: (context) => Scaffold(
                body: Center(
                  child: TextButton(
                    onPressed: () => Navigator.of(context).push(
                      MaterialPageRoute<void>(
                        builder: (_) =>
                            Scaffold(appBar: AppBar(title: const Text('第二页'))),
                      ),
                    ),
                    child: const Text('进去'),
                  ),
                ),
              ),
            ),
          ),
        ),
      ));
      await tester.pump();
      await tester.pump();
    }

    testWidgets('推入一页：登记一条贯通窗口的顶栏区域；退回来就撤掉', (tester) async {
      final host = FakeDesktopHost();
      addTearDown(host.close);
      await pumpApp(tester, host, true);
      expect(host.count('setCaptionRegions'), 0);

      await tester.tap(find.text('进去'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      // 800×600 的测试画布：整条顶栏（56 高）都留给自己点。
      expect(host.captionRegions, [
        [0.0, 0.0, 800.0, 56.0]
      ]);

      await tester.pageBack();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      expect(host.captionRegions, isEmpty);
    });

    testWidgets('自绘标题栏没开：不登记（系统标题栏不需要）', (tester) async {
      final host = FakeDesktopHost();
      addTearDown(host.close);
      await pumpApp(tester, host, false);

      await tester.tap(find.text('进去'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      expect(host.count('setCaptionRegions'), 0);
    });
  });

  testWidgets('播放页标题可以拖动，页面按钮和弹出菜单仍可点击', (tester) async {
    final host = FakeDesktopHost();
    addTearDown(host.close);
    await tester.pumpWidget(ProviderScope(
      overrides: [
        ...fakePlayerOverrides(),
        desktopHostProvider.overrideWithValue(host),
        windowFrameProvider.overrideWith((ref) => true),
      ],
      child: Consumer(builder: (context, ref, _) {
        return MaterialApp(
          navigatorObservers: [RouteDepthObserver(ref)],
          builder: (context, child) => CaptionStripGuard(child: child!),
          home: Builder(builder: (context) {
            return Scaffold(
              body: Stack(children: [
                Positioned(
                  left: 330,
                  top: 0,
                  child: ExcludeFromCaption(
                    regions: ref.read(captionRegionsProvider),
                    child: const SizedBox(width: 140, height: 56),
                  ),
                ),
                Center(
                  child: TextButton(
                    onPressed: () => openPlayerPage(context),
                    child: const Text('打开播放页'),
                  ),
                ),
              ]),
            );
          }),
        );
      }),
    ));
    await tester.pumpAndSettle();
    bool clickable(Offset point) => host.captionRegions
        .any((r) => Rect.fromLTRB(r[0], r[1], r[2], r[3]).contains(point));
    const titleSpace = Offset(400, 28);
    expect(clickable(titleSpace), isTrue);

    await tester.tap(find.text('打开播放页'));
    await tester.pumpAndSettle();
    expect(clickable(titleSpace), isFalse);
    expect(clickable(tester.getCenter(find.byTooltip('收起播放页'))), isTrue);
    expect(clickable(tester.getCenter(find.text('1.0×'))), isTrue);

    await tester.tap(find.text('1.0×'));
    await tester.pumpAndSettle();
    expect(clickable(titleSpace), isTrue);
    await tester.tapAt(const Offset(12, 200));
    await tester.pumpAndSettle();
    expect(clickable(titleSpace), isFalse);

    await tester.tap(find.byTooltip('收起播放页'));
    await tester.pumpAndSettle();
    expect(clickable(titleSpace), isTrue);
  });
}
