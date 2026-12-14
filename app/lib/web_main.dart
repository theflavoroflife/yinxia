// 网页端的入口（design.md §23.4「网页入口怎么起来」、§23.8 第 6 步）。浏览器里只有
// 界面：核心留在电脑上，数据经 WebCoreClient（/api/call、/api/events）向电脑上的
// 音匣要，播放用 <audio>，配置放在浏览器里。
//
// 起来的时候先问一句「这个浏览器配对过没有」（GET /api/session），三种结果：
//   · 配对过：进主界面（YinxiaApp）。coreClientProvider 换成 WebCoreClient，配置
//     从 localStorage 读——桌面入口 main.dart 里那一大段启动代码（核心、下载配置、
//     扫描、同步）网页上都不要，那些都是电脑上的事；
//   · 没配对（401）：配对页，配好了重新进一次页面；
//   · 连不上：「连不上电脑上的音匣」页，重试也是重新进一次页面。
// 「重新进一次页面」（reloadPage）而不是在原地换一份 ProviderScope：配对 / 解除
// 配对之后所有缓存着的 provider 都得清掉重来，整页重来最省事，也不会留半截状态。
//
// 这个文件 import 了 package:web，只有网页编得了它；它依赖的东西里只有
// core/web/browser_transport.dart 也是这样，其余都是从网页入口出发也编得了的
// 纯文件——棘轮用例（test/web_compat_test.dart）盯着这件事，基线是空的。
import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:web/web.dart' show window;

import 'config/app_config.dart';
import 'config/app_config_store.dart';
import 'config/providers.dart';
import 'core/web/browser_transport.dart';
import 'core/web/web_core_client.dart';
import 'core/web/web_session.dart';
import 'features/library/providers.dart' show coreClientProvider;
import 'ui/app.dart';
import 'ui/settings/web_settings_page.dart' show unpairProvider;
import 'ui/theme/theme.dart';
import 'ui/web/startup_pages.dart';

/// 等「配对过没有」那一句最多等这么久。浏览器的 fetch 自己不超时：电脑关着、
/// 地址栏里的 IP 又恰好没人应的话，它能等上一分多钟——这期间页面是白的。
const kStartTimeout = Duration(seconds: 10);

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  // 网页是从哪台电脑的哪个端口打开的，接口、事件流、音频、封面就都在这个地址下。
  final base = Uri.base;
  final config = await loadAppConfig('');
  // 先把「正在连接」画出来，再去问：问的那一句可能要等一会儿。
  runApp(_gateway(page: const _ConnectingPage(), mode: config.theme));

  final transport = BrowserWebTransport();
  final start = await checkSession(transport, base)
      .timeout(kStartTimeout, onTimeout: () => WebStart.unreachable);
  final address = '${base.host}${base.hasPort ? ':${base.port}' : ''}';
  switch (start) {
    case WebStart.paired:
      // 之后任何一个请求回了 401（电脑那边解除了这台浏览器的配对）就重新进一次
      // 页面，回到配对页。上面问的那一句没配对时也会回 401，所以问完才接上。
      transport.onUnauthorized = reloadPage;
      runApp(_pairedApp(base, transport, config));
    case WebStart.unpaired:
      runApp(_gateway(
        mode: config.theme,
        page: PairingPage(
          address: address,
          onSubmit: (code, name) =>
              pairWithCode(transport, base, code, name: name),
          reload: reloadPage,
        ),
      ));
    case WebStart.unreachable:
      runApp(_gateway(
        mode: config.theme,
        page: UnreachablePage(address: address, onRetry: reloadPage),
      ));
  }
}

/// 重新进一次页面（配好了、解除了、会话没了、重试，都走这里）。
void reloadPage() {
  window.location.reload();
}

/// 配对过之后的主界面：和桌面入口同一份 YinxiaApp，只是几样东西换成网页的。
Widget _pairedApp(Uri base, BrowserWebTransport transport, AppConfig config) {
  return ProviderScope(
    overrides: [
      coreClientProvider.overrideWith((ref) {
        final client = WebCoreClient(base: base, transport: transport);
        ref.onDispose(client.dispose);
        return client;
      }),
      appConfigProvider.overrideWithValue(config),
      // 主题模式从浏览器里存的配置起步（和桌面入口一样），之后由设置页改。
      themeModeProvider.overrideWith((_) => config.theme),
      // 设置页的「解除配对」：让电脑上的音匣作废这台浏览器的会话，再重新进一次
      // 页面（回到配对页）。
      unpairProvider.overrideWithValue(() async {
        await unpairBrowser(transport, base);
        reloadPage();
      }),
    ],
    child: const YinxiaApp(),
  );
}

/// 主界面之前的那几页（连接中、配对、连不上）共用的根：深浅两套主题跟着配置走，
/// 没有壳。
Widget _gateway({required Widget page, required AppThemeMode mode}) {
  return MaterialApp(
    title: '音匣',
    theme: buildYxLightTheme(),
    darkTheme: buildYxDarkTheme(),
    themeMode: switch (mode) {
      AppThemeMode.dark => ThemeMode.dark,
      AppThemeMode.light => ThemeMode.light,
      AppThemeMode.system => ThemeMode.system,
    },
    home: page,
  );
}

class _ConnectingPage extends StatelessWidget {
  const _ConnectingPage();

  @override
  Widget build(BuildContext context) {
    return const Scaffold(body: Center(child: CircularProgressIndicator()));
  }
}
