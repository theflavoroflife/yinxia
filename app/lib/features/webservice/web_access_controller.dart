// 网页访问的开关和状态（design.md §23.5「什么时候开」、§23.8 第 7 步）。
//
// 设置页「网页访问」卡和壳的启动 / 退出都只跟这个控制器打交道：它管一个
// WebService 的开和关——按配置里的端口绑所有网卡，没有网页文件、端口被占时把
// 原因说出来；改端口时重开；出配对码；解除配过对的浏览器；列出局域网地址。
// 只依赖 dart:io、Flutter 的 ChangeNotifier 和纯 Dart 的模型，不 import
// Riverpod；它要的「数据目录在哪、歌词怎么找、音频在哪、写操作之后戳谁」都由
// App 这边用回调交进来（web_access_io.dart），所以能对着真的 WebService 在
// 回环地址上测。
//
// 只在 Windows 上用（网页那一支和手机上根本不会构造它）。
import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:yinxia/l10n/yx_l10n.dart';

import '../../config/app_config.dart';
import '../../core/core_client.dart';
import '../../platform/yx_platform.dart';
import 'web_clients.dart';
import 'web_service.dart';

/// 缺省的网页文件目录：程序旁边的 `web\`（安装包把它放在 yinxia.exe 旁边，
/// 本机打包脚本放在交付目录里）。
String defaultWebRoot() {
  final dir = File(YxPlatform.resolvedExecutable).parent.path;
  return '$dir${YxPlatform.pathSeparator}web';
}

/// 网页文件齐不齐的判断：目录里有 `index.html` 就算齐。
bool hasWebFilesIn(String webRoot) =>
    File('$webRoot${YxPlatform.pathSeparator}index.html').existsSync();

/// 这台电脑在局域网里的 IPv4 地址（去掉回环）。列不出来（没有网卡、权限不够）
/// 就是空表；服务照样能开，只是卡片上没有地址可抄。
Future<List<String>> lanIPv4Addresses() async {
  final out = <String>[];
  try {
    final interfaces =
        await NetworkInterface.list(type: InternetAddressType.IPv4);
    for (final interface in interfaces) {
      for (final address in interface.addresses) {
        if (!address.isLoopback) out.add(address.address);
      }
    }
  } on Object {
    // 列不出来就空着。
  }
  return out;
}

class WebAccessController extends ChangeNotifier {
  WebAccessController({
    required CoreClient Function() core,
    required AppConfig config,
    required Future<void> Function() saveConfig,
    required Future<String?> Function() dataDir,
    required String webRoot,
    required String appVersion,
    AudioLookup? audio,
    LyricsLookup? lyrics,
    void Function(String method)? onWrite,
    DateTime Function()? now,
    this.host = '0.0.0.0',
    int? port,
  })  : _core = core,
        _config = config,
        _saveConfig = saveConfig,
        _dataDir = dataDir,
        _webRoot = webRoot,
        _appVersion = appVersion,
        _audio = audio,
        _lyrics = lyrics,
        _onWrite = onWrite,
        _now = now ?? DateTime.now,
        _port = port;

  /// 开服务的时候才去拿核心（设置页在核心没注入的用例里也要能画出这张卡）。
  final CoreClient Function() _core;
  final AppConfig _config;
  final Future<void> Function() _saveConfig;

  /// 核心起来之后才有数据目录（`app.info`）；null = 还没有。
  final Future<String?> Function() _dataDir;
  final String _webRoot;
  final String _appVersion;
  final AudioLookup? _audio;
  final LyricsLookup? _lyrics;
  final void Function(String method)? _onWrite;
  final DateTime Function() _now;

  /// 绑哪个地址。缺省所有网卡（§23.3）；用例里传 `127.0.0.1`。
  final String host;

  /// 不看配置、固定监听这个端口（用例里传 0 让系统挑）；null = 用配置里的。
  final int? _port;

  WebService? _service;
  bool _starting = false;
  String? _problem;
  List<String> _addresses = const [];
  String? _code;
  DateTime? _codeExpiresAt;

  // ---------------------------------------------------------------- 只读

  /// 配置里网页访问开不开（`web.enabled`）。
  bool get enabled => _config.webEnabled;

  /// 配置里的端口（`web.port`）。
  int get configuredPort => _config.webPort;

  bool get isRunning => _service != null;

  /// 正在开（绑端口、读名单要等一小会儿）。
  bool get starting => _starting;

  /// 正在监听的端口；没在跑时为 null（配置的端口被占时可能换不了，
  /// 所以卡片上显示的是这个）。
  int? get port => _service?.port;

  /// 上一次没能开起来的原因；开着时为 null。
  String? get problem => _problem;

  /// 网页文件目录。
  String get webRoot => _webRoot;

  bool get hasWebFiles => hasWebFilesIn(_webRoot);

  /// 当前有效的配对码；没出过、或者已经过期时为 null。
  String? get pairingCode {
    final expires = _codeExpiresAt;
    if (_code == null || expires == null) return null;
    return expires.isAfter(_now()) ? _code : null;
  }

  /// 当前配对码的有效期到什么时候；没有有效的码时为 null。
  DateTime? get pairingCodeExpiresAt =>
      pairingCode == null ? null : _codeExpiresAt;

  /// 配对码还剩多久失效（按 [_now] 算，所以用例里能拨钟）；没有码时为 null。
  Duration? get pairingCodeRemaining =>
      pairingCode == null ? null : _codeExpiresAt!.difference(_now());

  /// 配过对的浏览器（`web-clients.json`）。没在跑时读不到名单（服务还没读文件）。
  List<WebClient> get clients =>
      _service?.clients.clients ?? const <WebClient>[];

  /// 局域网里可以打开的地址（`http://<ip>:<端口>`）；开起来的时候列一次。
  List<String> get addresses => _addresses;

  // ---------------------------------------------------------------- 动作

  /// 数据目录（核心的 `app.info` 给的）；核心还没起来时为 null。
  Future<String?> resolveDataDir() => _dataDir();

  /// 一首歌的歌词，交给网页服务的形状；没有歌词为 null。和桌面播放页同一份
  /// （改过的 → 本地 → 在线，§6.2）。
  Future<Map<String, dynamic>?> lyricsFor(String trackId) async {
    final lookup = _lyrics;
    return lookup == null ? null : await lookup(trackId);
  }

  /// 开服务。没有网页文件、端口被占、数据目录还没准备好时不开，把原因放在
  /// [problem] 里。已经在跑、或者正在开时什么都不做。
  Future<void> start() async {
    if (_service != null || _starting) return;
    _starting = true;
    notifyListeners();
    final wanted = _port ?? _config.webPort;
    try {
      if (!hasWebFiles) {
        _problem = yxTr('没有找到网页文件（{path}）',
            {'path': '$_webRoot${YxPlatform.pathSeparator}index.html'});
        return;
      }
      final dataDir = await _dataDir();
      if (dataDir == null || dataDir.isEmpty) {
        _problem = yxTr('数据目录还没有准备好，稍后再试');
        return;
      }
      final service = WebService(
        core: _core(),
        dataDir: dataDir,
        appVersion: _appVersion,
        webRoot: _webRoot,
        audio: _audio,
        lyrics: _lyrics,
        onWrite: _onWrite,
        now: _now,
        onClientsChanged: notifyListeners,
      );
      try {
        await service.start(host: host, port: wanted);
      } on SocketException catch (error) {
        _problem = switch (error.osError?.errorCode) {
          // Windows 10048（WSAEADDRINUSE）、Linux 98（EADDRINUSE）。
          10048 || 98 => yxTr('端口 {port} 已被别的程序占用，换一个端口再试', {'port': wanted}),
          _ => yxTr('端口 {port} 没法监听（{reason}）', {
              'port': wanted,
              'reason': error.osError?.message ?? error.message,
            }),
        };
        return;
      }
      _service = service;
      _problem = null;
      _addresses = await lanIPv4Addresses();
    } on Object catch (error) {
      _problem = yxTr('网页服务没能启动：{error}', {'error': error});
    } finally {
      _starting = false;
      notifyListeners();
    }
  }

  /// 关服务。没在跑时什么都不做。
  Future<void> stop() async {
    final service = _service;
    _service = null;
    _code = null;
    _codeExpiresAt = null;
    if (service != null) await service.stop();
    notifyListeners();
  }

  /// 改开关：写进配置、落盘，然后现开 / 现关。
  Future<void> setEnabled(bool value) async {
    _config.webEnabled = value;
    await _saveConfig();
    if (value) {
      await start();
    } else {
      await stop();
    }
    notifyListeners();
  }

  /// 改端口：写进配置、落盘；正在跑的话换到新端口上重开。
  Future<void> setPort(int value) async {
    _config.webPort = value;
    await _saveConfig();
    if (_service != null) {
      await stop();
      await start();
    }
    notifyListeners();
  }

  /// 出一个配对码（6 位数字、5 分钟内有效，§23.3）。服务没在跑时回 null。
  /// 再出一个，前一个作废。
  String? issuePairingCode() {
    final service = _service;
    if (service == null) return null;
    _code = service.issuePairingCode();
    _codeExpiresAt = service.pairingCodeExpiresAt;
    notifyListeners();
    return _code;
  }

  /// 解除一个配过对的浏览器。
  Future<void> revoke(String token) async {
    await _service?.revokeClient(token);
    notifyListeners();
  }

  @override
  void dispose() {
    // 壳退出时先等过 stop()；这里是兜底（比如测试没收尾）。
    unawaited(_service?.stop() ?? Future<void>.value());
    _service = null;
    super.dispose();
  }
}
