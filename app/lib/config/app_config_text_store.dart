// 配置放在「按字符串键存一段字符串」的存储里（design.md §23.4 表里 AppConfig 那一行）。
// 网页那一支用它：整份 JSON 存在浏览器的 localStorage 里（app_config_web.dart 把
// localStorage 包成这里的 [ConfigTextStore]）。逻辑写在这里、不碰浏览器，用例在原生端
// 对着一个内存版的存储验（test/config/app_config_text_store_test.dart）。
//
// 和 app_config_file.dart 同一套规矩：存储里没有、或者存的不是合法的 JSON 对象，都给
// 默认值——第一次 save 修复；不认识的字段原样留着。
import 'dart:convert';

import 'app_config.dart';

/// 一小块能按字符串键存取字符串的地方（localStorage 的形状）。
abstract interface class ConfigTextStore {
  String? read(String key);

  void write(String key, String value);
}

/// 配置在存储里的键名。
const kAppConfigStoreKey = 'yinxia.config';

/// 从 [store] 读入配置；之后每次 save 都写回同一个存储。
Future<AppConfig> loadAppConfigFromStore(ConfigTextStore store) async {
  var json = <String, dynamic>{};
  final raw = store.read(kAppConfigStoreKey);
  if (raw != null) {
    try {
      final decoded = jsonDecode(raw);
      if (decoded is Map<String, dynamic>) json = decoded;
    } on FormatException {
      // 坏 JSON：给默认值，第一次 save 修复。
    }
  }
  return AppConfig.fromJson(json, persist: (json) {
    store.write(kAppConfigStoreKey, jsonEncode(json));
  });
}
