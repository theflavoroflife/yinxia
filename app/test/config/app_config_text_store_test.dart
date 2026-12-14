// 配置放在「按字符串键存字符串」的存储里（design.md §23.4 表里 AppConfig 那一行）：
// 网页那一支把 localStorage 包成这种存储，逻辑在这里对着一个内存版的存储验。
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:yinxia/config/app_config.dart';
import 'package:yinxia/config/app_config_text_store.dart';
import 'package:yinxia/playback/playback_queue.dart' show PlayMode;

class _MapStore implements ConfigTextStore {
  final values = <String, String>{};

  @override
  String? read(String key) => values[key];

  @override
  void write(String key, String value) => values[key] = value;
}

void main() {
  late _MapStore store;

  setUp(() {
    store = _MapStore();
  });

  test('存储里什么都没有：全部是默认值', () async {
    final config = await loadAppConfigFromStore(store);

    expect(config.version, 1);
    expect(config.theme, AppThemeMode.light);
    expect(config.volume, 0.65);
    expect(config.playMode, PlayMode.repeatAll);
    expect(store.values, isEmpty);
  });

  test('存过的读得回来；改了之后 save 写回同一个键', () async {
    store.values[kAppConfigStoreKey] =
        '{"version":1,"theme":"dark","volume":0.2}';

    final config = await loadAppConfigFromStore(store);
    expect(config.theme, AppThemeMode.dark);
    expect(config.volume, 0.2);

    config
      ..theme = AppThemeMode.system
      ..volume = 0.8;
    await config.save();

    final again =
        await loadAppConfigFromStore(_MapStore()..values.addAll(store.values));
    expect(again.theme, AppThemeMode.system);
    expect(again.volume, 0.8);
    expect(store.values.keys, [kAppConfigStoreKey]);
  });

  test('存的不是 JSON 对象：给默认值，下一次 save 把它修复', () async {
    for (final bad in ['不是 JSON', '[1,2,3]', '"字符串"', '']) {
      store.values[kAppConfigStoreKey] = bad;
      final config = await loadAppConfigFromStore(store);
      expect(config.volume, 0.65, reason: '存的是「$bad」');

      config.volume = 0.3;
      await config.save();
      expect(jsonDecode(store.values[kAppConfigStoreKey]!),
          containsPair('volume', 0.3));
    }
  });

  test('不认识的字段原样留着', () async {
    store.values[kAppConfigStoreKey] = '{"version":1,"以后才有的字段":42}';

    final config = await loadAppConfigFromStore(store);
    config.volume = 0.5;
    await config.save();

    expect(jsonDecode(store.values[kAppConfigStoreKey]!),
        containsPair('以后才有的字段', 42));
  });
}
