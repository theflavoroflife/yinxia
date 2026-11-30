// §8.2 config.json 的最小落地：M3 需要的字段（version / volume /
// playMode / lastSession）先接上，其余键（theme / roots / download / …）
// 原样透传保留——等设置页和 M5 收尾时逐个搬进来，结构不再变。
//
// §8.2 的三条规矩都遵守：
//  · 写入「临时文件 + rename」，断电不留半截 JSON；
//  · 未知字段保留（前向兼容）：整份 map 原样在手，typed getter/setter
//    只动自己那几个键；
//  · 缺失字段用默认值补齐。
//
// 读文件失败（坏 JSON / 读不了）不抛：给默认值继续跑——配置坏了不该
// 挡 App 启动，第一次 save 会把它修回来。
library;

import 'dart:convert';
import 'dart:io';

import '../playback/playback_queue.dart';

class AppConfig {
  AppConfig._(this._path, this._json);

  /// 测试用：不挂文件的空配置（fake_player.dart 用）。save() 是空操作。
  AppConfig.forTesting()
      : _path = '',
        _json = {'version': 1};

  final String _path;
  final Map<String, dynamic> _json;

  /// 从 `config.json` 读入。[dataDir] 是 §8.1 的数据目录。文件不存在/
  /// 损坏都给默认值——首次启动和配置损坏是同一条路径。
  static Future<AppConfig> load(String dataDir) async {
    final path =
        '$dataDir${Platform.pathSeparator}config.json';
    var json = <String, dynamic>{};
    final file = File(path);
    if (file.existsSync()) {
      try {
        final decoded = jsonDecode(file.readAsStringSync());
        if (decoded is Map<String, dynamic>) json = decoded;
      } on FormatException {
        // 坏 JSON：给默认值，第一次 save 修复。
      }
    }
    final config = AppConfig._(path, json);
    config.version; // 触发一次缺省补齐（version 是所有字段的门面）。
    return config;
  }

  /// §8.2 的 schema 版本。现在只有 1。
  int get version {
    final v = _json['version'];
    if (v is int) return v;
    _json['version'] = 1;
    return 1;
  }

  // —— 音量（§6.3：0..1 线性存储，v² 映射在 PlayerService） ——

  double get volume {
    final v = _json['volume'];
    if (v is num && v >= 0 && v <= 1) return v.toDouble();
    return 0.65; // §8.2 示例值当默认。
  }

  set volume(double value) {
    _json['volume'] = value < 0 ? 0 : (value > 1 ? 1 : value);
  }

  // —— 播放模式（§6.3 四种；线上值见 [PlayMode] 的注释） ——

  static const _modeNames = {
    'sequential': PlayMode.sequential,
    'repeatAll': PlayMode.repeatAll,
    'repeatOne': PlayMode.repeatOne,
    'shuffle': PlayMode.shuffle,
  };

  PlayMode get playMode {
    final v = _json['playMode'];
    if (v is String && _modeNames.containsKey(v)) return _modeNames[v]!;
    return PlayMode.repeatAll; // §8.2 示例值当默认。
  }

  set playMode(PlayMode value) {
    _json['playMode'] = _modeNames.entries
        .singleWhere((e) => e.value == value)
        .key;
  }

  // —— 上次会话（§8.2 lastSession：启动恢复用） ——

  String get lastTrackId {
    final v = _json['lastSession'];
    if (v is Map<String, dynamic>) {
      final id = v['trackId'];
      if (id is String) return id;
    }
    return '';
  }

  int get lastPositionMs {
    final v = _json['lastSession'];
    if (v is Map<String, dynamic>) {
      final p = v['positionMs'];
      if (p is int && p >= 0) return p;
    }
    return 0;
  }

  /// lastSession 两个字一起写（Dart 的 setter 只准一个参数，成对语义的
  /// 就用方法）。
  void setLastSession(String trackId, int positionMs) {
    _json['lastSession'] = {
      'trackId': trackId,
      'positionMs': positionMs < 0 ? 0 : positionMs,
    };
  }

  /// 落盘：临时文件 + rename（§8.2）。同一目录下 rename 是原子的，
  /// 断电只可能丢这一次写，不可能留半截。测试实例（没有文件）是空操作。
  Future<void> save() async {
    if (_path.isEmpty) return;
    final tmp = File('$_path.tmp');
    await tmp.writeAsString(const JsonEncoder().convert(_json));
    await tmp.rename(_path);
  }
}
