// 网页端的入口（design.md §23）。浏览器里只有界面：核心留在电脑上，数据经
// WebCoreClient（/api/call、/api/events）向电脑上的音匣要，播放用 <audio>。
//
// 2026-12-14（§23.8 第 5 步收尾）：主界面（YinxiaApp → AppShell）接进来了。
// 界面代码里原生才有的部分都已按 §23.4 的办法开过口子（开关文件），从这
// 个入口出发走得到的文件里没有一个是网页上编不了的——棘轮用例
// （test/web_compat_test.dart）盯着这件事，基线是空的。
//
// 还不能真的用（第 6 步）：配对页、WebCoreClient 的传输层（package:web）、
// <audio> 播放后端、浏览器里的配置都还没接——现在打开页面，壳一建就会去
// 要播放后端（网页那一支抛「还没有接」）。第 6 步在 YinxiaApp 前面加配对
// 那一层，并把 coreClientProvider、playerServiceProvider 等换成网页的实现。
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import 'ui/app.dart';

void main() {
  runApp(const ProviderScope(child: YinxiaApp()));
}
