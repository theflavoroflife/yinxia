// §8.2 config.json 的 Riverpod 暴露。和 coreClientProvider /
// downloadSettingsProvider 同一个立场：AppConfig 必须在 main 启动期
// load 完成后 override 注入——直接读没注入的它，拿到的是说明错误而不是
// NoSuchMethodError 迷雾。
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'app_config.dart';

final appConfigProvider = Provider<AppConfig>((ref) {
  throw StateError('appConfigProvider 没有 override：main 应该在启动时 '
      'loadAppConfig(dataDir) 完成后注入。');
});

/// 主题模式（§8.2 theme）。StateProvider 而不是让 MaterialApp 直接读 AppConfig：
/// 设置页切主题时它得立刻重建，而 AppConfig 是可变对象、不会通知任何人。启动时
/// 由 main 用 config 里的值 override；设置页改完同时写回 config 和这里。
/// 这里自己的缺省和 `AppConfig.theme` 的回退值保持一致（没存过 = 浅色）。
final themeModeProvider =
    StateProvider<AppThemeMode>((ref) => AppThemeMode.light);

/// 界面语言模式（`locale`）。与 `themeModeProvider` 同样走 StateProvider：
/// 设置页或顶栏切换语言时 MaterialApp 立刻重建并写回 AppConfig。
/// 默认 zhHans 以保住裸 ProviderScope 单测的中文断言；真实入口（main.dart /
/// web_main.dart）在启动时用 `config.locale`（缺省 system）override。
final localeModeProvider =
    StateProvider<AppLocaleMode>((ref) => AppLocaleMode.zhHans);
