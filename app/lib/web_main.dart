// 网页端的入口（design.md §23）。浏览器里只有界面：核心留在电脑上，数据经
// WebCoreClient（/api/call、/api/events）向电脑上的音匣要，播放用 <audio>。
//
// 现在只是一个空壳（§23.8 第 4 步）：证明 `flutter build web --wasm` 编得过，
// 并且棘轮用例（test/web_compat_test.dart）已经登记了这个入口、基线是空的
// ——从它出发走得到的文件里，挡路的一个都不许有。第 5 步起把 AppShell 这条路
// 接进来（YinxiaApp、配对页、WebCoreClient 的传输层），每接一块就多走得到一些
// 文件，它们都得先按 §23.4 的办法开过口子。
import 'package:material_ui/material_ui.dart';

import 'ui/theme/theme.dart';

void main() {
  runApp(const _WebPlaceholder());
}

/// 占位页：写着「网页端」。真正的主界面（YinxiaApp）到第 5、6 步才接进来。
class _WebPlaceholder extends StatelessWidget {
  const _WebPlaceholder();

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: '音匣',
      theme: buildYxLightTheme(),
      darkTheme: buildYxDarkTheme(),
      themeMode: ThemeMode.system,
      home: const Scaffold(
        body: Center(child: Text('网页端')),
      ),
    );
  }
}
