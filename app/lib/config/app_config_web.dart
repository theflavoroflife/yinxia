// 配置的网页那一支（design.md §23.4 表里 AppConfig 那一行、§23.8 第 6 步）：整份
// JSON 存在浏览器的 localStorage 里。主题、音量、播放模式、上次听到的位置……留在
// 「这台设备上的这个浏览器」里，不和电脑上的音匣互通（要互通的那几样——收藏、歌单、
// 播放记录——都在电脑上的核心里）。
//
// 读写的逻辑在 app_config_text_store.dart（纯 Dart）；这里只是把 localStorage 包成
// 它要的那种存储。网页上没有数据目录，[dataDir] 用不上。
import 'package:web/web.dart' show Storage, window;

import 'app_config.dart';
import 'app_config_text_store.dart';

Future<AppConfig> loadAppConfig(String dataDir) =>
    loadAppConfigFromStore(_openStore());

/// 浏览器不让用 localStorage 时（禁了站点数据、没给 same-origin 的内嵌框架）读它会
/// 抛：这时配置只放在内存里，关了页面就回到默认值——不该因此打不开页面。
ConfigTextStore _openStore() {
  try {
    final storage = window.localStorage;
    storage.getItem(kAppConfigStoreKey);
    return _LocalStorageStore(storage);
  } catch (_) {
    return _MemoryStore();
  }
}

class _LocalStorageStore implements ConfigTextStore {
  const _LocalStorageStore(this._storage);

  final Storage _storage;

  @override
  String? read(String key) => _storage.getItem(key);

  @override
  void write(String key, String value) {
    try {
      _storage.setItem(key, value);
    } catch (_) {
      // 存满了（一个站点一般只有 5 MB）：这一次不落盘，配置留在内存里。
    }
  }
}

/// 内存里的存储：浏览器不让用 localStorage 时的替身。
class _MemoryStore implements ConfigTextStore {
  final _values = <String, String>{};

  @override
  String? read(String key) => _values[key];

  @override
  void write(String key, String value) => _values[key] = value;
}
