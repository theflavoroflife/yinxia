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
