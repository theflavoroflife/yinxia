// design.md §19.15：音乐源在桌面设置内容区打开，保留窗口外壳。
// 百度网盘（§19.5.3 落地注）：没带应用配置的构建入口禁用；带了的话「连接
// 百度网盘」弹对话框显示用户码、让原生打开授权页，用户确认后账号进列表。
// 网络代理（§19.2 #23，FR-7.7）：页尾的卡片三选一 + 手动地址，账号「⋯」菜单里的
// 「走代理」开关。
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:yinxia/config/app_config.dart';
import 'package:yinxia/core/ffi/core_methods.dart';
import 'package:yinxia/core/net/proxy.dart';
import 'package:yinxia/features/library/providers.dart';
import 'package:yinxia/features/sources/account_repository.dart';
import 'package:yinxia/features/sources/build_secrets.dart';
import 'package:yinxia/features/sources/credential_store.dart';
import 'package:yinxia/features/sources/providers.dart';
import 'package:yinxia/features/sources/storage_provider.dart';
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

/// 「代理地址」那个输入框。顶栏还有一个搜索框，不能按类型找 TextField。
final _addressField = find.byWidgetPredicate(
    (widget) => widget is TextField && widget.decoration?.labelText == '代理地址');

/// pumpAndSettle，但最多等 10 秒：卡住时直接报在哪一步，不用等缺省的 10 分钟。
Future<void> _settle(WidgetTester tester) => tester.pumpAndSettle(
    const Duration(milliseconds: 100),
    EnginePhase.sendSemanticsUpdate,
    const Duration(seconds: 10));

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
    expect(find.text('重新扫描'), findsOneWidget);
    expect(find.text('全部重新扫描'), findsOneWidget);
    expect(find.text('自动扫描新增音乐'), findsOneWidget);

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

  testWidgets('网络代理（FR-7.7）：手动填写时先验地址再保存，状态行跟着设置变', (tester) async {
    tester.view.physicalSize = const Size(1280, 720);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final fixture = await CoreFixture.open(registerTeardown: false);
    final config = AppConfig.forTesting();
    // 系统代理给一个固定的值（不读这台机器的注册表），状态行才验得了。
    final repo = AccountRepository(fixture.core, MemoryCredentialStore(),
        proxyRules: ProxyRules(
            settings: () => config.proxySettings,
            system: () => const SystemProxy(server: '127.0.0.1:7897')));
    addTearDown(repo.close);
    await tester.pumpWidget(ProviderScope(
      overrides: [
        coreClientProvider.overrideWithValue(fixture.core),
        accountRepositoryProvider.overrideWithValue(repo),
        ...FakePlayer().overridesWith(config),
      ],
      child: const MaterialApp(home: AppShell()),
    ));
    await _settle(tester);
    await _openSources(tester);
    await tester.ensureVisible(find.text('网络代理'));
    await _settle(tester);
    // 缺省跟随系统：按系统代理走，没有地址框。
    expect(find.textContaining('Google Drive 的连接将经过代理 127.0.0.1:7897。'),
        findsOneWidget);
    expect(_addressField, findsNothing);

    await tester.ensureVisible(find.text('手动填写'));
    await tester.tap(find.text('手动填写'));
    await _settle(tester);
    expect(config.proxySettings.mode, ProxyMode.manual);
    expect(_addressField, findsOneWidget);

    // 填错的地址不落盘，框下面说明原因；状态行也说得通。
    await tester.enterText(_addressField, 'socks5://127.0.0.1:1080');
    await tester.tap(find.widgetWithText(FilledButton, '保存'));
    await _settle(tester);
    expect(find.textContaining('音匣只支持 HTTP 代理，不支持 SOCKS'), findsOneWidget);
    expect(config.proxySettings.url, '');
    expect(find.textContaining('还没有填写代理地址'), findsOneWidget);

    await tester.enterText(_addressField, '127.0.0.1:7890');
    await tester.tap(find.widgetWithText(FilledButton, '保存'));
    await _settle(tester);
    expect(config.proxySettings,
        const ProxySettings(mode: ProxyMode.manual, url: '127.0.0.1:7890'));
    expect(find.text('已保存'), findsOneWidget);
    expect(find.textContaining('将经过代理 127.0.0.1:7890。'), findsOneWidget);
    expect(find.textContaining('不支持 SOCKS'), findsNothing);

    // 切回「跟随系统」：地址留着（切回来不用重填），按系统代理走。
    await tester.ensureVisible(find.text('跟随系统'));
    await tester.tap(find.text('跟随系统'));
    await _settle(tester);
    expect(config.proxySettings,
        const ProxySettings(mode: ProxyMode.system, url: '127.0.0.1:7890'));
    expect(_addressField, findsNothing);
    expect(find.textContaining('将经过代理 127.0.0.1:7897。'), findsOneWidget);

    await tester.ensureVisible(find.text('不使用代理'));
    await tester.tap(find.text('不使用代理'));
    await _settle(tester);
    expect(config.proxySettings.mode, ProxyMode.none);
    expect(find.textContaining('Google Drive 目前直连：网络代理设成了「不使用代理」。'),
        findsOneWidget);
    await fixture.finishInBody();
  }, skip: !coreLibraryAvailable);

  testWidgets('账号的「⋯」菜单里有「走代理」开关：Google Drive 缺省走，其余缺省不走', (tester) async {
    tester.view.physicalSize = const Size(1280, 720);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final fixture = await CoreFixture.open(registerTeardown: false);
    await fixture.core.call(CoreMethods.accountUpsert, {
      'kind': 'gdrive',
      'identity': 'music@example.com',
      'displayName': '音乐账号',
    });
    await fixture.core.call(CoreMethods.accountUpsert, {
      'kind': 'webdav',
      'identity': 'https://nas.example.com/dav/|alice',
      'displayName': 'NAS',
      'config': {'baseUrl': 'https://nas.example.com/dav/'},
    });
    final repo = AccountRepository(fixture.core, MemoryCredentialStore());
    addTearDown(repo.close);
    await tester.pumpWidget(ProviderScope(
      overrides: [
        coreClientProvider.overrideWithValue(fixture.core),
        accountRepositoryProvider.overrideWithValue(repo),
        ...fakePlayerOverrides(),
      ],
      child: const MaterialApp(home: AppShell()),
    ));
    await _settle(tester);
    await _openSources(tester);
    expect(find.byTooltip('账号操作'), findsNWidgets(2));
    // 每个账号那一行里各有一个「⋯」。
    Finder menuOf(String displayName) => find.descendant(
        of: find.ancestor(
            of: find.text(displayName), matching: find.byType(ListTile)),
        matching: find.byTooltip('账号操作'));

    // Google Drive 的那一行：菜单里给的是「不经代理（直连）」（现在在走）。
    await tester.tap(menuOf('音乐账号'));
    await _settle(tester);
    expect(find.text('不经代理（直连）'), findsOneWidget);
    await tester.tapAt(const Offset(5, 5)); // 点菜单外面关掉
    await _settle(tester);
    expect(find.text('不经代理（直连）'), findsNothing);

    // NAS 的那一行：给的是「走代理」；点下去落进账号库，菜单文字跟着变。
    await tester.tap(menuOf('NAS'));
    await _settle(tester);
    expect(find.text('走代理'), findsOneWidget);
    // 菜单项点下去那一下要送一帧（弹出的菜单收场），随后的账号库写入是真的
    // FFI 调用——都放在 runAsync 里，顺手把账号库读出来核对。
    //
    // 在 runAsync 里调过核心之后，核心串行队列的最后一段挂在真事件循环上：
    // 之后 FakeAsync 这边的 core.call（包括 dispose 里的那一次）要等它转一圈，
    // 所以收尾的 finishInBody 也得留在 runAsync 里（§15.7 陷阱 9）。
    final accounts = await tester.runAsync(() async {
      await tester.tap(find.text('走代理'));
      await tester.pump();
      await Future<void>.delayed(const Duration(milliseconds: 300));
      await tester.pump();
      return fixture.core.call(CoreMethods.accountList);
    });
    await _settle(tester);
    final byName = {
      for (final account in accounts!['accounts'] as List)
        account['displayName'] as String: account['config'] as Map,
    };
    expect(byName['NAS']!['useProxy'], isTrue);
    expect(byName['音乐账号']!['useProxy'], isTrue);
    expect(find.textContaining('「NAS」的连接将经过网络代理'), findsOneWidget);

    // 再打开：菜单文字跟着变了（账号列表重新读过账号库）。
    await tester.tap(menuOf('NAS'));
    await _settle(tester);
    expect(find.text('不经代理（直连）'), findsOneWidget);
    await tester.tapAt(const Offset(5, 5));
    await _settle(tester);
    await tester.runAsync(fixture.finishInBody);
  }, skip: !coreLibraryAvailable);

  testWidgets('未内置 Google OAuth 客户端时弹出导入/粘贴 JSON 对话框并校验格式', (tester) async {
    tester.view.physicalSize = const Size(1280, 720);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final fixture = await CoreFixture.open(registerTeardown: false);
    final repo = AccountRepository(fixture.core, MemoryCredentialStore());
    addTearDown(repo.close);
    await tester.pumpWidget(ProviderScope(
      overrides: [
        coreClientProvider.overrideWithValue(fixture.core),
        accountRepositoryProvider.overrideWithValue(repo),
        googleDriveSupportedProvider.overrideWith((_) async => true),
        ...fakePlayerOverrides(),
      ],
      child: const MaterialApp(home: AppShell()),
    ));
    await _settle(tester);
    await _openSources(tester);

    await tester.tap(find.text('连接 Google Drive'));
    await _settle(tester);
    expect(find.text('选择 JSON 文件'), findsOneWidget);
    expect(find.text('或粘贴桌面应用 OAuth JSON 内容'), findsOneWidget);

    // 粘贴无效 JSON：对话框内报错、不关闭。
    await tester.enterText(
      find.descendant(
        of: find.byType(AlertDialog),
        matching: find.byType(TextField),
      ),
      '{"not":"valid"}',
    );
    await _settle(tester);
    await tester.tap(find.text('连接'));
    await _settle(tester);
    expect(find.text('请选择 Google Cloud 导出的桌面应用 OAuth JSON'), findsOneWidget);

    await tester.tap(find.text('取消'));
    await _settle(tester);
    await fixture.finishInBody();
  }, skip: !coreLibraryAvailable);

  testWidgets('内置构建期 Google OAuth 客户端时跳过导入对话框直接发起授权', (tester) async {
    tester.view.physicalSize = const Size(1280, 720);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final fixture = await CoreFixture.open(registerTeardown: false);
    Uri? prompted;
    final repo = AccountRepository(
      fixture.core,
      MemoryCredentialStore(),
      builtInGoogleClient: (
        id: '123456.apps.googleusercontent.com',
        secret: 'secret-value',
      ),
      authorizationPrompt: (request) async {
        prompted = request.authorization;
        throw const StorageException(
            StorageErrorCode.authRequired, '已取消 Google 授权');
      },
    );
    addTearDown(repo.close);
    await tester.pumpWidget(ProviderScope(
      overrides: [
        coreClientProvider.overrideWithValue(fixture.core),
        accountRepositoryProvider.overrideWithValue(repo),
        googleDriveSupportedProvider.overrideWith((_) async => true),
        ...fakePlayerOverrides(),
      ],
      child: const MaterialApp(home: AppShell()),
    ));
    await _settle(tester);
    await _openSources(tester);

    await tester.runAsync(() async {
      await tester.tap(find.text('连接 Google Drive'));
      await tester.pump();
      await Future<void>.delayed(const Duration(milliseconds: 200));
      await tester.pump();
    });
    await _settle(tester);

    // 没弹 JSON 导入对话框，直接拉起了带内置 client_id 的 Google 授权地址。
    expect(find.text('选择 JSON 文件'), findsNothing);
    expect(prompted, isNotNull);
    expect(prompted!.queryParameters['client_id'],
        '123456.apps.googleusercontent.com');
    await tester.runAsync(fixture.finishInBody);
  }, skip: !coreLibraryAvailable);
}
