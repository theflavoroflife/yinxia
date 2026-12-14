// §8.2 config.json 的读和写。AppConfig 是不碰 IO 的纯模型（网页上也要编它，
// design.md §23.4），文件这一头单独放在这里：经开关文件 app_config_store.dart
// 拿（main.dart 和用例都走 `loadAppConfig`），网页上编不到这个文件。
import 'dart:convert';
import 'dart:io';

import '../core/atomic_file.dart' show renameOverSync;
import '../platform/yx_platform.dart';
import 'app_config.dart';

/// 从数据目录里的 `config.json` 读入。[dataDir] 是 §8.1 的数据目录。文件不存在/
/// 损坏都给默认值——首次启动和配置损坏是同一条路径。
Future<AppConfig> loadAppConfig(String dataDir) async {
  final path = '$dataDir${YxPlatform.pathSeparator}config.json';
  var json = <String, dynamic>{};
  final file = File(path);
  if (file.existsSync()) {
    try {
      final decoded = jsonDecode(file.readAsStringSync());
      if (decoded is Map<String, dynamic>) json = decoded;
    } on FormatException {
      // 坏 JSON：给默认值，第一次 save 修复。
    } on FileSystemException {
      // 读不了（被占用 / 权限）或不是合法 UTF-8（readAsStringSync 抛的
      // 也是这个）：同上，给默认值。
    }
  }
  return AppConfig.fromJson(json, persist: (json) => _write(path, json));
}

/// 落盘：临时文件 + rename（§8.2）。同一目录下 rename 是原子的，断电只可能
/// 丢这一次写，不可能留半截。
void _write(String path, Map<String, dynamic> json) {
  final tmp = File('$path.tmp');
  tmp.writeAsStringSync(const JsonEncoder().convert(json));
  // 被别的程序占着（杀毒软件在扫刚写出来的文件）时等一下再改名。
  renameOverSync(tmp, File(path));
}
