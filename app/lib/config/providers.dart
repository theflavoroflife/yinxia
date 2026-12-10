// §8.2 config.json 的 Riverpod 暴露。和 coreClientProvider /
// downloadSettingsProvider 同一个立场：AppConfig 必须在 main 启动期
// load 完成后 override 注入——直接读没注入的它，拿到的是说明错误而不是
// NoSuchMethodError 迷雾。
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'app_config.dart';

final appConfigProvider = Provider<AppConfig>((ref) {
  throw StateError('appConfigProvider 没有 override：main 应该在启动时 '
      'AppConfig.load(dataDir) 完成后注入。');
});

/// 主题模式（§8.2 theme）。StateProvider 而不是让 MaterialApp 直接读 AppConfig：
/// 设置页切主题时它得立刻重建，而 AppConfig 是可变对象、不会通知任何人。启动时
/// 由 main 用 config 里的值 override；设置页改完同时写回 config 和这里。
/// 这里自己的缺省和 `AppConfig.theme` 的回退值保持一致（没存过 = 浅色）。
final themeModeProvider =
    StateProvider<AppThemeMode>((ref) => AppThemeMode.light);
