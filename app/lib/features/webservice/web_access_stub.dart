// 网页访问的替身（design.md §23.4、§23.8 第 7 步）：浏览器里没有「在电脑上开
// 服务」这回事——壳的启动 / 退出和设置页经开关文件 web_access.dart 拿到的就是
// 这几个什么都不做的东西。原生那一支在 web_access_io.dart。
import 'package:flutter_riverpod/flutter_riverpod.dart';

/// 这个平台上有没有网页访问（原生那一支：只有 Windows 有）。
bool get webAccessSupported => false;

/// 占位：原生那一支是 `Provider<WebAccessController?>`。别在网页上读它。
final webAccessControllerProvider = Provider<Object?>((ref) => null);

void startWebAccessOnLaunch(WidgetRef ref) {}

Future<void> stopWebAccessOnQuit(WidgetRef ref) async {}
