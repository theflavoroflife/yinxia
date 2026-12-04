// design.md §19.15：音乐源在桌面设置内容区打开，保留窗口外壳。
// 百度网盘（§19.5.3 落地注）：没带应用配置的构建入口禁用；带了的话「连接
// 百度网盘」弹对话框显示用户码、让原生打开授权页，用户确认后账号进列表。
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:yinxia/core/ffi/core_methods.dart';
import 'package:yinxia/features/library/providers.dart';
import 'package:yinxia/features/sources/account_repository.dart';
import 'package:yinxia/features/sources/build_secrets.dart';
import 'package:yinxia/features/sources/credential_store.dart';
import 'package:yinxia/features/sources/providers.dart';
import 'package:yinxia/platform/desktop_host.dart';
import 'package:yinxia/ui/app_shell.dart';
import 'package:yinxia/ui/playback/player_bar.dart';
import 'package:yinxia/ui/settings/sources_page.dart';
import 'package:yinxia/ui/shell/sidebar.dart';
import 'package:yinxia/ui/shell/top_bar.dart';

import '../core_test_util.dart';
import '../fake_desktop_host.dart';
import '../fake_player.dart';
import '../features/sources/fake_baidu_oauth.dart';
import '../features/sources/fake_pan_server.dart';

/// 对话框里显示的用户码（SelectableText）。
Finder _userCode(String code) => find.byWidgetPredicate(
    (widget) => widget is SelectableText && widget.data == code);

/// 打开设置 → 音乐源。
Future<void> _openSources(WidgetTester tester) async {
  await tester.tap(
      find.descendant(of: find.byType(YxSidebar), matching: find.text('设置')));
  await tester.pumpAndSettle();
  await tester.tap(find.text('音乐源'));
  await tester.pumpAndSettle();
  expect(find.byType(SourcesPage), findsOneWidget);
}

void main() {
  testWidgets('音乐源只替换设置内容区，并用目录名称显示远程根', (tester) async {
    tester.view.physicalSize = const Size(1280, 720);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final fixture = await CoreFixture.open(registerTeardown: false);
    const albumRoot = 'gdrive://folder/music-id';
    final account = await fixture.core.call(CoreMethods.accountUpsert, {
      'kind': 'gdrive',
      'identity': 'music@example.com',
      'displayName': '音乐账号',
    });
    await fixture.core.call(CoreMethods.libraryAddRoot, {
      'kind': 'gdrive',
      'accountId': account['id'],
      'path': albumRoot,
      'locator': 'music-id',
      'displayName': 'music',
    });
    await tester.pumpWidget(ProviderScope(
      overrides: [
        coreClientProvider.overrideWithValue(fixture.core),
        ...fakePlayerOverrides(),
      ],
      child: const MaterialApp(home: AppShell()),
    ));
    await tester.pumpAndSettle();
    final settings =
        find.descendant(of: find.byType(YxSidebar), matching: find.text('设置'));
    final player = find.byType(PlayerBar).evaluate().single;
    final topBar = find.byType(YxTopBar).evaluate().single;
    await tester.tap(settings);
    await tester.pumpAndSettle();
    expect(find.text(albumRoot), findsNothing);

    await tester.tap(find.text('音乐源'));
    await tester.pumpAndSettle();
    expect(find.byType(SourcesPage), findsOneWidget);
    expect(find.byType(PlayerBar).evaluate().single, same(player));
    expect(find.byType(YxTopBar).evaluate().single, same(topBar));
    expect(settings, findsOneWidget);
    expect(find.text('存储账号'), findsOneWidget);
    expect(find.text('远程文件夹'), findsOneWidget);
    expect(find.text('music'), findsOneWidget);
    expect(find.text(albumRoot), findsNothing);
    expect(find.text('添加文件夹'), findsOneWidget);

    await tester.tap(find.byTooltip('返回设置'));
    await tester.pumpAndSettle();
    expect(find.byType(SourcesPage), findsNothing);
    expect(find.text('音乐源'), findsOneWidget);
    await fixture.finishInBody();
  }, skip: !coreLibraryAvailable);

  testWidgets('没带百度网盘应用配置的构建：入口禁用，说明「此构建未配置」', (tester) async {
    tester.view.physicalSize = const Size(1280, 720);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final fixture = await CoreFixture.open(registerTeardown: false);
    await tester.pumpWidget(ProviderScope(
      overrides: [
        coreClientProvider.overrideWithValue(fixture.core),
        ...fakePlayerOverrides(),
      ],
      child: const MaterialApp(home: AppShell()),
    ));
    await tester.pumpAndSettle();
    await _openSources(tester);
    final button = find.widgetWithText(OutlinedButton, '连接百度网盘');
    expect(button, findsOneWidget);
    expect(tester.widget<OutlinedButton>(button).onPressed, isNull);
    expect(find.textContaining('此构建未配置'), findsOneWidget);
    await fixture.finishInBody();
  }, skip: !coreLibraryAvailable);

  testWidgets('连接百度网盘：对话框显示用户码并打开授权页，确认后账号进列表', (tester) async {
    tester.view.physicalSize = const Size(1280, 720);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final fixture = await CoreFixture.open(registerTeardown: false);
    // widget 用例缺省把 HttpClient 换成「一律 400」的假件；这条路要真的打回环
    // 服务，把全局覆盖撤掉（只在这条用例里）。
    final httpOverrides = HttpOverrides.current;
    HttpOverrides.global = null;
    addTearDown(() => HttpOverrides.global = httpOverrides);
    // 回环假服务也得在真事件循环里起：在 FakeAsync 里 bind 的服务端口，它
    // 收发事件的续体排在假时钟上，客户端永远等不到响应。
    late FakePanServer pan;
    late FakeBaiduOAuth oauth;
    await tester.runAsync(() async {
      pan = await FakePanServer.start('yinxia');
      pan.validTokens.add('access-1');
      oauth = await FakeBaiduOAuth.start();
    });
    addTearDown(() async {
      await pan.close();
      await oauth.close();
    });
    final host = FakeDesktopHost();
    addTearDown(host.close);
    final repo = AccountRepository(fixture.core, MemoryCredentialStore(),
        baiduApp: const BaiduApp(
            appKey: 'key', secretKey: 'secret', appName: 'yinxia'),
        baiduOauthEndpoint: oauth.endpoint,
        baiduEndpoint: pan.endpoint,
        baiduLocateEndpoint: pan.endpoint);
    addTearDown(repo.close);
    await tester.pumpWidget(ProviderScope(
      overrides: [
        coreClientProvider.overrideWithValue(fixture.core),
        accountRepositoryProvider.overrideWithValue(repo),
        desktopHostProvider.overrideWithValue(host),
        ...fakePlayerOverrides(),
      ],
      child: const MaterialApp(home: AppShell()),
    ));
    await tester.pumpAndSettle();
    await _openSources(tester);
    // 用户「已经在网页上确认」：轮询第一下就能拿到令牌。
    oauth.approved = true;
    // 授权要碰回环服务：对话框是在点下去之后的第一帧里建出来、授权请求也在
    // 那一帧的 initState 里起的——所以那一帧也得在 runAsync 里送，否则请求
    // 排在假时钟上永远回不来（§15.7 陷阱 3 / §7.1 落地注）。
    await tester.runAsync(() async {
      await tester.tap(find.text('连接百度网盘'));
      await tester.pump();
      await Future<void>.delayed(const Duration(milliseconds: 500));
      await tester.pump();
    });
    await tester.pump(const Duration(milliseconds: 500));
    expect(_userCode('ABCD1234'), findsOneWidget);
    expect(find.textContaining('授权码 5 分钟内有效'), findsOneWidget);
    expect(
        host.lastArgs('openUrl')!['url'], 'https://openapi.baidu.com/device');
    expect(find.text('此构建未配置'), findsNothing);

    // 等授权走完：对话框自己关掉（退场动画要靠带时间的 pump 送完），账号行
    // 出现。
    for (var i = 0;
        i < 100 && _userCode('ABCD1234').evaluate().isNotEmpty;
        i++) {
      await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 50)));
      await tester.pump(const Duration(milliseconds: 100));
    }
    expect(_userCode('ABCD1234'), findsNothing);
    expect(find.text('小明'), findsWidgets);
    expect(find.textContaining('/apps/yinxia'), findsOneWidget);
    expect(find.textContaining('百度网盘已连接'), findsOneWidget);
    await fixture.finishInBody();
  }, skip: !coreLibraryAvailable);
}
