// 网页那一支（design.md §23.4）：不退进程（浏览器里关不掉页面），没有崩溃
// 提示（日志在电脑上，网页这边不读文件）。
import 'package:flutter/widgets.dart' show BuildContext;

const kAppCanQuit = false;

void exitProcess() {
  throw UnsupportedError('网页上不退进程（design.md §23.4）');
}

void maybeShowCrashPrompt(BuildContext context, Map<String, dynamic> info) {}
