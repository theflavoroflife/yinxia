// §8.2 config.json：typed 存取集中在这一层。M3 接了 version / volume /
// playMode / lastSession；M5 收尾接 scanOnStart / download（dir /
// concurrency / qualityTier）/ transcode（ffmpeg / format / quality /
// jobs）/ sources.jamendo.clientId；M7 接 desktop（closeToTray /
// trayHintShown，§7.6 托盘）；theme 见下面「主题」一段；network.proxy 是应用内
// 代理（FR-7.7）。没接：
//   · roots：库根目录的唯一真源是 library.db（设置页读核心），再写一份
//     进 config 会两头真源打架；
//   · sync：P1 接上（server / token / deviceName / lastSyncAt，§6.7）；游标在核心。
// download.wifiOnly 在 M8 接上（Android，§18.9）；quotaBytes 是移动端
// 限额的位（P2），只透传不消费。§8.2 其余三条规矩都遵守：
//  · 写入「临时文件 + rename」，断电不留半截 JSON（落盘在 app_config_file.dart）；
//  · 未知字段保留（前向兼容）：整份 map 原样在手，typed getter/setter
//    只动自己那几个键；
//  · 缺失字段用默认值补齐。
//
// 这个文件是纯模型，不碰 IO——网页上也要编它（design.md §23.4）。读文件、写
// 文件在 app_config_file.dart（经开关文件 app_config_store.dart 拿）；读坏了
// 不抛、给默认值继续跑是在那一边处理的：配置坏了不该挡 App 启动，第一次
// save 会把它修回来。
library;

import 'dart:math' as math;

import '../core/net/proxy_settings.dart';
import '../core/paths.dart' show rebaseAbsolutePath;
import '../platform/yx_platform.dart';
import '../playback/audio_backend.dart' show kEqBandCount, kEqGainLimit;
import '../playback/player_service.dart' show kMaxCrossfadeSeconds;
import '../playback/playback_queue.dart';

/// 每次改动之后要落盘时调，拿到的是要写出去的整份 JSON。
typedef AppConfigPersist = void Function(Map<String, dynamic> json);

class AppConfig {
  AppConfig._(this._json, this._persist);

  /// 测试用：不落盘的空配置（fake_player.dart 用）。save() 是空操作。
  /// 测试默认锁定简体中文，避免 CI 英文系统环境破坏既有中文断言用例。
  AppConfig.forTesting() : this._({'version': 1, 'locale': 'zh-Hans'}, null);

  final Map<String, dynamic> _json;
  final AppConfigPersist? _persist;

  /// 已经读出来的整份 JSON 交进来（文件 / 浏览器存储的读写在 app_config_file.dart
  /// 和网页那一支里），之后归这份配置管；缺的键按默认值补齐。[persist] 每次改动
  /// 之后调，null = 只放在内存里。
  factory AppConfig.fromJson(Map<String, dynamic> json,
      {AppConfigPersist? persist}) {
    final config = AppConfig._(json, persist);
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

  // —— 主题（§8.2 theme）：深 / 浅 / 跟随系统。没存过的用浅色（2026-12-10 起，
  // 网易云也是白色那套缺省）；存过的照存过的来——这个键只在用户点主题菜单 /
  // 设置页「外观」时才写，所以老配置里的 dark 是选过的，不替人改。 ——

  /// §8.2 的 `theme` 字段。线上值 `dark` / `light` / `system`；没存过、存了
  /// 别的值都当 light。
  AppThemeMode get theme {
    final v = _json['theme'];
    for (final m in AppThemeMode.values) {
      if (m.name == v) return m;
    }
    return AppThemeMode.light;
  }

  set theme(AppThemeMode value) => _json['theme'] = value.name;

  // —— 界面语言（locale）：跟随系统 / 简体中文 / 繁體中文 / English / 日本語 / 한국어。
  // 没存过时按跟随系统算（AppConfig.forTesting 显式写 zh-Hans 以保证单测稳定）。 ——

  /// 界面语言设置。线上值：`system` / `zh-Hans` / `zh-Hant` / `en` / `ja` / `ko`。
  AppLocaleMode get locale {
    final v = _json['locale'];
    if (v is String) {
      return AppLocaleMode.fromCode(v);
    }
    return AppLocaleMode.system;
  }

  set locale(AppLocaleMode value) => _json['locale'] = value.code;

  // —— 音量（§6.3：保存 0..1 的滑块位置） ——

  double get volume {
    final v = _json['volume'];
    if (v is num && v >= 0 && v <= 1) return v.toDouble();
    return 0.65; // §8.2 示例值当默认。
  }

  set volume(double value) {
    _json['volume'] = value < 0 ? 0 : (value > 1 ? 1 : value);
  }

  // —— 倍速（FR-5.3：0.5–2.0，缺省原速；越界/坏值回 1.0） ——

  double get playbackRate {
    final v = _json['playbackRate'];
    if (v is num && v >= 0.5 && v <= 2.0) return v.toDouble();
    return 1.0;
  }

  set playbackRate(double value) {
    _json['playbackRate'] = value.clamp(0.5, 2.0).toDouble();
  }

  /// 音乐库「歌曲」页是否按「每日随机」（当天 0 点作为随机种子）排列，缺省关。
  bool get libraryDailyRandom {
    final v = _group('library')['dailyRandom'];
    return v is bool ? v : false;
  }

  set libraryDailyRandom(bool value) =>
      _group('library')['dailyRandom'] = value;

  // —— 无缝播放 / 均衡器（FR-5.7 / FR-5.8；§8.2 playback 子对象）——

  /// 切歌不留静音间隙（mpv gapless-audio）。缺省开——大部分人听不出间隙
  /// 以外的差别，开了没有副作用。
  bool get playbackGapless {
    final v = _group('playback')['gapless'];
    return v is bool ? v : true;
  }

  set playbackGapless(bool value) => _group('playback')['gapless'] = value;

  /// 默认音频输出设备变了（拔耳机）时暂停（FR-5.6，仅 Windows 有通知）。
  /// 缺省开——手机上的行为一样，桌面别反着来。
  bool get playbackPauseOnUnplug {
    final v = _group('playback')['pauseOnUnplug'];
    return v is bool ? v : true;
  }

  set playbackPauseOnUnplug(bool value) =>
      _group('playback')['pauseOnUnplug'] = value;

  /// Windows WASAPI 独占直通模式（`audio-exclusive`）：绕过系统混音器与重采样。
  /// 缺省关——开启后播放期间其他软件暂时无法出声，交给有发烧需求的用户手动打开。
  bool get playbackAudioExclusive {
    final v = _group('playback')['audioExclusive'];
    return v is bool ? v : false;
  }

  set playbackAudioExclusive(bool value) =>
      _group('playback')['audioExclusive'] = value;

  /// 淡入淡出（FR-5.7，§6.3）。Windows 默认开启，保留用户明确保存过的选择。
  bool get playbackFade {
    final v = _group('playback')['fade'];
    return v is bool ? v : YxPlatform.isWindows;
  }

  set playbackFade(bool value) => _group('playback')['fade'] = value;

  /// 交叉淡化（FR-5.7，§6.3）：两首叠着放多少秒，0 = 关，上限见
  /// [kMaxCrossfadeSeconds]。缺省关——叠着放会改动专辑里前后两首的衔接
  /// （现场版、古典），想听的人自己在设置里拖开；坏值 / 越界按 0 算。
  int get playbackCrossfade {
    final v = _group('playback')['crossfade'];
    return v is int && v > 0 ? math.min(v, kMaxCrossfadeSeconds) : 0;
  }

  set playbackCrossfade(int seconds) =>
      _group('playback')['crossfade'] = math.max(0, seconds);

  /// 远程网盘（Google Drive）流媒体播放音质策略：
  ///   · `auto`（默认）：Wi-Fi / 桌面优先原音质，移动流量或手机网页自动走云端省流副本；
  ///   · `saver`：始终优先播放云端省流副本（AAC 192k，省约 80%–85% 流量）；
  ///   · `original`：始终播放原始文件（无损 FLAC 等）。
  StreamQualityMode get playbackStreamQuality {
    final v = _group('playback')['streamQuality'];
    for (final m in StreamQualityMode.values) {
      if (m.name == v) return m;
    }
    return StreamQualityMode.auto;
  }

  set playbackStreamQuality(StreamQualityMode value) =>
      _group('playback')['streamQuality'] = value.name;

  /// 省 VPN 流量智能播放源路由：优先按 L1 本地/缓存 → L2 在线搜歌（国内源） →
  /// L3 QQ Cookie 登录源 → L4 Google Drive → L5 群晖的顺序解析远程曲目。缺省关。
  bool get playbackPreferOnlineSources {
    final v = _group('playback')['preferOnlineSources'];
    return v is bool ? v : false;
  }

  set playbackPreferOnlineSources(bool value) =>
      _group('playback')['preferOnlineSources'] = value;

  /// 锁定「始终播原文件」的曲目 ID 列表（跳过 L2/L3 在线源替代）。
  List<String> get playbackForceOriginalTrackIds {
    final v = _group('playback')['forceOriginalTrackIds'];
    if (v is! List) return const [];
    return [for (final item in v) '$item'];
  }

  set playbackForceOriginalTrackIds(List<String> value) =>
      _group('playback')['forceOriginalTrackIds'] = List<String>.of(value);

  /// 「在线搜歌」红心收藏的 JSON 数组（方案 1：不强制下载，按需解析直链/缓存播放）。
  String get onlineFavoritesJson {
    final v = _group('library')['onlineFavorites'];
    return v is String ? v : '';
  }

  set onlineFavoritesJson(String value) =>
      _group('library')['onlineFavorites'] = value;

  /// 均衡器开关。缺省关：默认声音就是录音师给的。
  bool get eqEnabled {
    final v = _group('playback')['eqEnabled'];
    return v is bool ? v : false;
  }

  set eqEnabled(bool value) => _group('playback')['eqEnabled'] = value;

  /// 连续播放且无手动操作时的自动暂停时长（分钟，0 = 关闭，上限 480）。
  /// 未存过时按平台缺省：PC 桌面与 Web 浏览器默认 120（2 小时），防摘下耳机离开后
  /// 一直白放；手机端（Android / iOS）默认 0（关闭），避免通勤/锁屏听歌被误打断。
  int get playbackIdlePauseMinutes {
    final v = _group('playback')['idlePauseMinutes'];
    if (v is int && v >= 0 && v <= 480) return v;
    return (YxPlatform.isAndroid || YxPlatform.isIOS) ? 0 : 120;
  }

  set playbackIdlePauseMinutes(int value) =>
      _group('playback')['idlePauseMinutes'] = value.clamp(0, 480);

  /// 定时关闭「智能防打断」偏好：临近结束前有切歌等主动操作自动顺延 10 分钟。
  bool get sleepTimerSmart {
    final v = _group('playback')['sleepTimerSmart'];
    return v is bool ? v : false;
  }

  set sleepTimerSmart(bool value) =>
      _group('playback')['sleepTimerSmart'] = value;

  /// 定时关闭「播完整首歌再停止播放」偏好。
  bool get sleepTimerFinishTrack {
    final v = _group('playback')['sleepTimerFinishTrack'];
    return v is bool ? v : false;
  }

  set sleepTimerFinishTrack(bool value) =>
      _group('playback')['sleepTimerFinishTrack'] = value;

  /// 均衡器各段增益（dB），按 [kEqBands] 的顺序，长度不够 / 超出的按 0 补、
  /// 值夹在 ±[kEqGainLimit]。config 里手写错了也不该让播放挂掉。
  List<double> get eqGains {
    final v = _group('playback')['eqGains'];
    return [
      for (var i = 0; i < kEqBandCount; i++)
        (v is List && i < v.length && v[i] is num)
            ? (v[i] as num)
                .toDouble()
                .clamp(-kEqGainLimit, kEqGainLimit)
                .toDouble()
            : 0.0,
    ];
  }

  set eqGains(List<double> value) => _group('playback')['eqGains'] = [
        for (var i = 0; i < kEqBandCount; i++) i < value.length ? value[i] : 0.0
      ];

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
    _json['playMode'] =
        _modeNames.entries.singleWhere((e) => e.value == value).key;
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

  List<String> get lastQueueIds {
    final v = _json['lastSession'];
    final ids = v is Map<String, dynamic> ? v['queueIds'] : null;
    if (ids is List && ids.every((id) => id is String && id.isNotEmpty)) {
      return List.unmodifiable(ids.cast<String>());
    }
    return const [];
  }

  int get lastQueueIndex {
    final v = _json['lastSession'];
    final index = v is Map<String, dynamic> ? v['queueIndex'] : null;
    return index is int ? index : -1;
  }

  /// 当前曲、断点和队列一起保存，避免恢复列表循环时队列只剩当前曲。
  void setLastSession(String trackId, int positionMs,
      {List<String> queueIds = const [], int queueIndex = -1}) {
    _json['lastSession'] = {
      'trackId': trackId,
      'positionMs': positionMs < 0 ? 0 : positionMs,
      'queueIds': List.unmodifiable(queueIds),
      'queueIndex': queueIndex,
    };
  }

  // —— 启动扫描（§8.2 scanOnStart） ——

  bool get scanOnStart {
    final v = _json['scanOnStart'];
    return v is bool ? v : true; // §8.2 示例值当默认。
  }

  set scanOnStart(bool value) => _json['scanOnStart'] = value;

  /// 监视音乐文件夹，文件变了自动增量扫（design.md §13.1）。null = 没设过，
  /// 按平台缺省：桌面开、移动端关（电池 / SAF 路径不一定能 watch）。
  bool? get watchFolders {
    final v = _json['watchFolders'];
    return v is bool ? v : null;
  }

  set watchFolders(bool? value) => _json['watchFolders'] = value;

  /// 实际生效的值（平台缺省算进去）。
  bool get watchFoldersEffective =>
      watchFolders ?? !(YxPlatform.isAndroid || YxPlatform.isIOS);

  // —— 远程音乐源自动扫描（Google Drive / WebDAV / 百度网盘增量发现新歌） ——

  /// 是否在后台定期增量扫描远程音乐源目录。缺省开：仅列目录并读取新增/变更
  /// 曲目的头尾标签，不下载音频文件，让云盘里新增的歌自动出现在曲库中。
  bool get remoteAutoScan {
    final v = _group('library')['remoteAutoScan'];
    return v is bool ? v : true;
  }

  set remoteAutoScan(bool value) => _group('library')['remoteAutoScan'] = value;

  /// 远程音乐源自动扫描间隔（分钟，夹在 [15, 1440]）。缺省 360（每 6 小时）。
  int get remoteAutoScanMinutes {
    final v = _group('library')['remoteAutoScanMinutes'];
    if (v is int && v >= 15 && v <= 1440) return v;
    return 360;
  }

  set remoteAutoScanMinutes(int value) =>
      _group('library')['remoteAutoScanMinutes'] = value.clamp(15, 1440);

  /// 上次远程自动扫描完成的时刻（unix 毫秒）。0 = 尚未记过（按远程目录的
  /// lastScanAt 推算）。
  int get remoteLastAutoScanAt {
    final v = _group('library')['remoteLastAutoScanAt'];
    return v is int && v >= 0 ? v : 0;
  }

  set remoteLastAutoScanAt(int value) =>
      _group('library')['remoteLastAutoScanAt'] = value < 0 ? 0 : value;

  // —— 下载（§8.2 download）。设置页（§7.2）不含下载条目：dir /
  // concurrency 没有控件，手编 config.json 于下次启动生效；qualityTier
  // 由设置页「音质档位」写。 ——

  /// 子对象不存在就建一个挂上去（save() 会连着整份 _json 一起落盘）。
  Map<String, dynamic> _group(String key) {
    final v = _json[key];
    if (v is Map<String, dynamic>) return v;
    final m = <String, dynamic>{};
    _json[key] = m;
    return m;
  }

  /// 落盘根目录。空 = 用 App 的平台默认（main 的 defaultDownloadDir）。
  String get downloadDir {
    final v = _group('download')['dir'];
    return v is String ? v : '';
  }

  set downloadDir(String value) => _group('download')['dir'] = value;

  /// 并发槽位（1–6）。null = 没配，main 不传给 download.configure、
  /// 由核心取自己的默认——免得「没写就是 3」覆盖掉核心以后换的默认值。
  int? get downloadConcurrency {
    final v = _group('download')['concurrency'];
    if (v is int && v >= 1 && v <= 6) return v;
    return null;
  }

  set downloadConcurrency(int? value) {
    if (value == null) {
      _group('download').remove('concurrency');
      return;
    }
    _group('download')['concurrency'] = value.clamp(1, 6);
  }

  /// 音质档位的线上值（losslessFirst / compact / auto）。消费侧用
  /// `QualityTier.parse`（features/discover/data/music_source.dart）容错。
  String get downloadQualityTier {
    final v = _group('download')['qualityTier'];
    return v is String ? v : 'losslessFirst'; // §8.2 示例值当默认。
  }

  set downloadQualityTier(String value) =>
      _group('download')['qualityTier'] = value;

  /// 仅 Wi-Fi 下载（§8.2 download.wifiOnly，§18.9）。只在手机上生效：
  /// 点下载时如果走的是计费网络（移动数据 / 热点）就先拦一下。缺省开——
  /// 一首无损几十 MB，默认替用户省流量。
  bool get downloadWifiOnly {
    final v = _group('download')['wifiOnly'];
    return v is bool ? v : true;
  }

  set downloadWifiOnly(bool value) => _group('download')['wifiOnly'] = value;

  // —— 转码（§8.2 transcode）：「转换格式…」对话框的默认值。真正生效
  // 的是 transcode.start 的入参（§8.2 的立场），这里只存上次的选择。 ——

  /// ffmpeg 可执行文件路径。空 = 按 transcode.md §2.1 自动查找。
  String get transcodeFfmpeg {
    final v = _group('transcode')['ffmpeg'];
    return v is String ? v : '';
  }

  set transcodeFfmpeg(String value) => _group('transcode')['ffmpeg'] = value;

  /// Windows 本地 MFLAC 转换使用的两个工具路径（§6.6）。
  String get transcodeUm {
    final value = _group('transcode')['um'];
    return value is String ? value : '';
  }

  set transcodeUm(String value) => _group('transcode')['um'] = value;

  String get transcodeQmpcHelper {
    final value = _group('transcode')['qmpcHelper'];
    return value is String ? value : '';
  }

  set transcodeQmpcHelper(String value) =>
      _group('transcode')['qmpcHelper'] = value;

  /// 上次用的目标格式（flac / mp3 / aac）。缺省 flac——对话框 v1 的
  /// 初始选择就是它（§8.2 示例里的 mp3 是示例不是默认）。
  String get transcodeFormat {
    final v = _group('transcode')['format'];
    return v is String ? v : 'flac';
  }

  set transcodeFormat(String value) => _group('transcode')['format'] = value;

  /// 上次用的有损质量（320k / 256k / …，线上值见 TranscodeQuality）。
  String get transcodeQuality {
    final v = _group('transcode')['quality'];
    return v is String ? v : '320k'; // §8.2 示例值当默认。
  }

  set transcodeQuality(String value) => _group('transcode')['quality'] = value;

  /// 并发作业数。缺省 4（§8.2 示例值）。
  int get transcodeJobs {
    final v = _group('transcode')['jobs'];
    if (v is int && v >= 1) return v;
    return 4;
  }

  set transcodeJobs(int value) =>
      _group('transcode')['jobs'] = value < 1 ? 1 : value;

  /// 上次「导出到 Walkman」选的目标目录（FR-3.13）。空 = 没导出过。
  /// 设备每次插上盘符多半不变，记住它省得每次都翻一遍目录树。
  String get transcodeWalkmanDir {
    final v = _group('transcode')['walkmanDir'];
    return v is String ? v : '';
  }

  set transcodeWalkmanDir(String value) =>
      _group('transcode')['walkmanDir'] = value;

  // —— 在线曲源（§8.2 sources.jamendo.clientId） ——

  /// Jamendo clientId。空 = 没配，发现页整块不展示（§6.4 unconfigured）。
  String get jamendoClientId {
    final v = _json['sources'];
    if (v is Map<String, dynamic>) {
      final jamendo = v['jamendo'];
      if (jamendo is Map<String, dynamic>) {
        final id = jamendo['clientId'];
        if (id is String) return id;
      }
    }
    return '';
  }

  set jamendoClientId(String value) {
    final sources = _group('sources');
    final jamendo = sources['jamendo'];
    final m = jamendo is Map<String, dynamic> ? jamendo : <String, dynamic>{};
    m['clientId'] = value;
    sources['jamendo'] = m;
  }

  /// 已知曲源 id，也是缺省优先级（FR-2.7）。
  static const knownSources = ['jamendo', 'archive'];

  /// 曲源开关（§8.2 `sources.<id>.enabled`，缺省开）。Jamendo 开着但没配
  /// clientId 时照样不参与——那是「能不能用」，这是「要不要用」。
  bool sourceEnabled(String id) {
    final v = _json['sources'];
    if (v is Map<String, dynamic>) {
      final s = v[id];
      if (s is Map<String, dynamic> && s['enabled'] is bool) {
        return s['enabled'] as bool;
      }
    }
    return true;
  }

  void setSourceEnabled(String id, bool value) {
    final sources = _group('sources');
    final s = sources[id];
    final m = s is Map<String, dynamic> ? s : <String, dynamic>{};
    m['enabled'] = value;
    sources[id] = m;
  }

  /// 多源中重复曲目合并显示（design.md §19.2 #6），缺省开启。
  bool get mergeDuplicateTracks {
    final v = _group('sources')['mergeDuplicates'];
    return v is bool ? v : true;
  }

  set mergeDuplicateTracks(bool value) =>
      _group('sources')['mergeDuplicates'] = value;

  /// 自定义离线缓存的父目录。空值使用应用数据下的默认缓存目录。
  String get offlineCacheDir {
    final value = _group('cache')['dir'];
    return value is String && value.trim().isNotEmpty ? value : '';
  }

  set offlineCacheDir(String value) => _group('cache')['dir'] = value;

  // —— iOS（design.md §20.5）：App 容器每次重装都换目录名，配置里记着的绝对
  // 路径会指着旧容器。启动时拿这个键比对（main 的 _rebaseIosPaths）。别的
  // 平台不读不写。 ——

  /// 上次启动时 iOS 的 App 容器目录。空 = 没记过（第一次启动，或者老版本）。
  String get iosContainerHome {
    final v = _group('ios')['containerHome'];
    return v is String ? v : '';
  }

  set iosContainerHome(String value) => _group('ios')['containerHome'] = value;

  /// 把配置里的绝对路径（下载目录、离线缓存目录）从 [from] 之下搬到 [to]
  /// 之下。返回有没有改动——改动过才需要 save()。
  bool rebaseAbsolutePaths(String from, String to) {
    var changed = false;
    final download = rebaseAbsolutePath(downloadDir, from, to);
    if (download != downloadDir) {
      downloadDir = download;
      changed = true;
    }
    final cache = rebaseAbsolutePath(offlineCacheDir, from, to);
    if (cache != offlineCacheDir) {
      offlineCacheDir = cache;
      changed = true;
    }
    return changed;
  }

  /// 离线音乐缓存上限；桌面缺省 8 GiB，Android / iOS 缺省 2 GiB（手机存储小，
  /// design.md §20.2）。
  int get cacheMaxBytes {
    final v = _group('cache')['maxBytes'];
    final fallback = YxPlatform.isAndroid || YxPlatform.isIOS
        ? 2 * 1024 * 1024 * 1024
        : 8 * 1024 * 1024 * 1024;
    return v is int && v >= 0 ? v : fallback;
  }

  set cacheMaxBytes(int value) =>
      _group('cache')['maxBytes'] = value < 0 ? 0 : value;

  bool get cacheAutoOnPlay {
    final v = _group('cache')['autoCacheOnPlay'];
    return v is bool ? v : true;
  }

  set cacheAutoOnPlay(bool value) => _group('cache')['autoCacheOnPlay'] = value;

  /// PC 端扫描完 Google Drive 后是否自动后台增量生成省流副本并清理已删除歌曲的失效副本。
  /// 缺省关（避免未开启时静默占用 CPU 与上传带宽），用户在设置里按需打开。
  bool get cacheAutoBuildStreamVariants {
    final v = _group('cache')['autoBuildStreamVariants'];
    return v is bool ? v : false;
  }

  set cacheAutoBuildStreamVariants(bool value) =>
      _group('cache')['autoBuildStreamVariants'] = value;

  /// PC 端可选指定的「Google Drive 对应本地同步目录」：生成省流副本时直接读本地
  /// 无损原文件转码，免去从云端反复下载 FLAC，也不会向曲库引入重复歌曲。
  String get cacheStreamVariantLocalDir {
    final v = _group('cache')['streamVariantLocalDir'];
    return v is String ? v : '';
  }

  set cacheStreamVariantLocalDir(String value) =>
      _group('cache')['streamVariantLocalDir'] = value.trim();

  // —— 歌词（§8.2 lyrics，design.md §6.2「在线歌词」）——

  /// 本地没有带时间轴的歌词时，拿歌名 / 歌手去网上找。缺省开——放上就有
  /// 歌词是大家习惯了的样子；介意把歌名 / 歌手 / 时长发出去的人关掉。
  bool get lyricsOnline {
    final v = _group('lyrics')['online'];
    return v is bool ? v : true;
  }

  set lyricsOnline(bool value) => _group('lyrics')['online'] = value;

  // —— 桌面悬浮歌词（design.md §7.8，只有 Windows 有）——

  /// 开着没有。缺省关：想用的人在设置页「歌词」卡或播放页上打开。
  bool get lyricsFloating {
    final v = _group('lyrics')['floating'];
    return v is bool ? v : false;
  }

  set lyricsFloating(bool value) => _group('lyrics')['floating'] = value;

  /// 锁定：鼠标点不到悬浮歌词，直接点到后面的窗口。
  bool get lyricsFloatingLocked {
    final v = _group('lyrics')['floatingLocked'];
    return v is bool ? v : false;
  }

  set lyricsFloatingLocked(bool value) =>
      _group('lyrics')['floatingLocked'] = value;

  /// 悬浮歌词显示两行（这一句的译文，没有译文就是下一句）。缺省开。
  bool get lyricsFloatingDualLine {
    final v = _group('lyrics')['floatingDualLine'];
    return v is bool ? v : true;
  }

  set lyricsFloatingDualLine(bool value) =>
      _group('lyrics')['floatingDualLine'] = value;

  /// 悬浮歌词主行的字号（逻辑像素；原生菜单给的是 32 / 44 / 56）。
  double get lyricsFloatingFontSize {
    final v = _group('lyrics')['floatingFontSize'];
    return v is num && v > 0 ? v.toDouble() : 44;
  }

  set lyricsFloatingFontSize(double value) =>
      _group('lyrics')['floatingFontSize'] = value;

  /// 悬浮歌词窗口左上角上一次被拖到的位置（物理像素，屏幕坐标）。
  /// 缺省 -1：还没拖过，原生那边放在默认位置（水平居中、屏幕偏下）。
  int get lyricsFloatingX {
    final v = _group('lyrics')['floatingX'];
    return v is int ? v : -1;
  }

  set lyricsFloatingX(int value) => _group('lyrics')['floatingX'] = value;

  int get lyricsFloatingY {
    final v = _group('lyrics')['floatingY'];
    return v is int ? v : -1;
  }

  set lyricsFloatingY(int value) => _group('lyrics')['floatingY'] = value;

  /// 已知歌词源 id，也是缺省顺序（前面的优先，design.md §13.6）。
  static const knownLyricsProviders = ['qq', 'lrclib'];

  /// 各家的展示名（设置页、歌词区底部「歌词来自 …」）。
  static const lyricsProviderNames = {'qq': 'QQ 音乐', 'lrclib': 'LRCLIB'};

  /// 某一家用不用（`lyrics.<id>.enabled`，缺省开）。
  bool lyricsProviderEnabled(String id) {
    final v = _group('lyrics')[id];
    if (v is Map<String, dynamic> && v['enabled'] is bool) {
      return v['enabled'] as bool;
    }
    return true;
  }

  void setLyricsProviderEnabled(String id, bool value) {
    final lyrics = _group('lyrics');
    final s = lyrics[id];
    final m = s is Map<String, dynamic> ? s : <String, dynamic>{};
    m['enabled'] = value;
    lyrics[id] = m;
  }

  /// 启用的那几家，按 [knownLyricsProviders] 的顺序。
  List<String> get enabledLyricsProviders => [
        for (final id in knownLyricsProviders)
          if (lyricsProviderEnabled(id)) id,
      ];

  /// 曲源优先级（§8.2 `sources.order`，前面的优先）。坏值/缺项宽容处理：
  /// 只认 [knownSources] 里的 id、去重，漏掉的按缺省顺序补在后面——新版本
  /// 加了曲源，老配置文件里没有它，不能就此看不见。
  List<String> get sourceOrder {
    final out = <String>[];
    final v = _json['sources'];
    final raw = v is Map<String, dynamic> ? v['order'] : null;
    if (raw is List) {
      for (final id in raw) {
        if (id is String && knownSources.contains(id) && !out.contains(id)) {
          out.add(id);
        }
      }
    }
    for (final id in knownSources) {
      if (!out.contains(id)) out.add(id);
    }
    return out;
  }

  set sourceOrder(List<String> value) =>
      _group('sources')['order'] = List<String>.of(value);

  // —— 同步（§8.2 sync，design.md §6.7）：L1 元数据同步的服务器与配对状态。 ——

  /// 服务器地址，形如 `http://nas:8720`。空 = 没配置。
  String get syncServer {
    final v = _group('sync')['server'];
    return v is String ? v : '';
  }

  set syncServer(String value) => _group('sync')['server'] = value;

  /// 配对时服务器签发的设备 token。空 = 没配对。§8.2 的 `enabled` 就是它：
  /// 有 token 才同步。
  String get syncToken {
    final v = _group('sync')['token'];
    return v is String ? v : '';
  }

  set syncToken(String value) => _group('sync')['token'] = value;

  /// 在服务器「已配对设备」列表里显示的名字。缺省「音匣」。
  String get syncDeviceName {
    final v = _group('sync')['deviceName'];
    return v is String && v.isNotEmpty ? v : '音匣';
  }

  set syncDeviceName(String value) =>
      _group('sync')['deviceName'] = value.trim();

  /// 上次同步成功的时刻（unix 毫秒）。0 = 从没同步过。游标不在这里——
  /// 它们在核心的 meta 表，和变更同一个事务落地（§6.7）。
  int get syncLastSyncAt {
    final v = _group('sync')['lastSyncAt'];
    return v is int ? v : 0;
  }

  set syncLastSyncAt(int value) => _group('sync')['lastSyncAt'] = value;

  /// 「随身携带」的歌单 id（L2 文件同步，requirements §8.4）：这些歌单里本机
  /// 还没有的歌会从同步服务器拉下来。空 = 没标记。
  List<String> get syncCarryPlaylists {
    final v = _group('sync')['carryPlaylists'];
    if (v is List) {
      return [
        for (final e in v)
          if (e is String && e.isNotEmpty) e,
      ];
    }
    return [];
  }

  set syncCarryPlaylists(List<String> value) =>
      _group('sync')['carryPlaylists'] = List<String>.of(value);

  /// 切换某个歌单的随身携带标记，返回切换后的状态。
  bool toggleCarryPlaylist(String playlistId) {
    final list = syncCarryPlaylists;
    final on = !list.contains(playlistId);
    syncCarryPlaylists = on
        ? [...list, playlistId]
        : list.where((e) => e != playlistId).toList();
    return on;
  }

  /// 配对时固定的服务器证书指纹（requirements §8.6，`https://` 才有；冒号分隔
  /// 大写十六进制）。空 = 明文 HTTP 或还没配对。服务器换证书要解除配对重配。
  String get syncFingerprint {
    final v = _group('sync')['fingerprint'];
    return v is String ? v : '';
  }

  set syncFingerprint(String value) => _group('sync')['fingerprint'] = value;

  /// 自动同步（配对后按固定间隔在后台跑，§6.7 补遗）。缺省开：配对本来就是
  /// 为了同步，关掉是少数人的偏好。
  bool get syncAutoSync {
    final v = _group('sync')['autoSync'];
    return v is bool ? v : true;
  }

  set syncAutoSync(bool value) => _group('sync')['autoSync'] = value;

  /// 自动同步的间隔（分钟，夹在 [2, 1440]）。网盘投递箱模式缺省 1440（每天一次）、
  /// 下限 2；服务器模式（局域网 NAS）沿用原来的缺省 15、下限 5。
  int get syncAutoSyncMinutes {
    final v = _group('sync')['autoSyncMinutes'];
    final mailbox = syncMode == SyncMode.mailbox;
    if (v is int && v >= (mailbox ? 2 : 5) && v <= 1440) return v;
    return mailbox ? 1440 : 15;
  }

  set syncAutoSyncMinutes(int value) =>
      _group('sync')['autoSyncMinutes'] = value.clamp(2, 1440);

  /// 同步模式（design.md §19.2 #24 / §19.13）：网盘投递箱和自建服务器二选一。
  /// 老配置里没有这个键：配对过 yinxiad 的取 `yinxiad`，其余 `off`。
  SyncMode get syncMode {
    final v = _group('sync')['mode'];
    if (v == 'mailbox') return SyncMode.mailbox;
    if (v == 'yinxiad') return SyncMode.yinxiad;
    if (v == 'off') return SyncMode.off;
    return syncToken.isNotEmpty ? SyncMode.yinxiad : SyncMode.off;
  }

  set syncMode(SyncMode value) => _group('sync')['mode'] = value.name;

  /// 播放历史和进度要不要同步（design.md §19.2 #20）。缺省开；关掉后发布时
  /// 排除 `history` / `playstate` 两个实体，本机照常记。
  bool get syncShareHistory {
    final v = _group('sync')['shareHistory'];
    return v is bool ? v : true;
  }

  set syncShareHistory(bool value) => _group('sync')['shareHistory'] = value;

  /// 退出同步之后，本机留在同步位置上的目录清理过没有（design.md §19.14 落地注
  /// 「清理旧同步数据」）。退出同步时清回 false；清理之后置 true，设置页不再给
  /// 「清理本机留下的同步数据」的入口。缺省 false：升级前退出过、还没清理的，
  /// 升级后看得到入口。
  bool get syncLeftoverCleaned {
    final v = _group('sync')['leftoverCleaned'];
    return v is bool ? v : false;
  }

  set syncLeftoverCleaned(bool value) =>
      _group('sync')['leftoverCleaned'] = value;

  // —— 桌面（§8.2 desktop，§7.6 托盘）：只有 Windows 消费，别的平台透传。 ——

  /// 点 ×（关窗）是缩到托盘而不是退出。缺省开——音乐播放器的通行做法，
  /// 关窗不该掐断正在放的歌；真退出走托盘菜单「退出」或 Ctrl+Q。
  bool get closeToTray {
    final v = _group('desktop')['closeToTray'];
    return v is bool ? v : true;
  }

  set closeToTray(bool value) => _group('desktop')['closeToTray'] = value;

  /// 「音匣仍在运行」的托盘气泡提示过没有。只在第一次缩到托盘时弹一次
  /// ——每次都弹就成了骚扰。
  bool get trayHintShown {
    final v = _group('desktop')['trayHintShown'];
    return v is bool ? v : false;
  }

  set trayHintShown(bool value) => _group('desktop')['trayHintShown'] = value;

  /// 自绘标题栏（design.md §7.1 落地注，2026-12-02）：窗口没有系统标题栏，
  /// 顶栏（标志、搜索框、主题 / 设置、最小化 / 最大化 / 关闭）由 App 自己画。
  /// 缺省开——网易云这样的桌面播放器都是这个样子。关掉回到系统标题栏。
  /// 只在 Windows 上有用；别的平台读到 true 也没有原生端接。
  bool get desktopCustomTitleBar {
    final v = _group('desktop')['customTitleBar'];
    return v is bool ? v : true;
  }

  set desktopCustomTitleBar(bool value) =>
      _group('desktop')['customTitleBar'] = value;

  // —— 网页访问（design.md §23.5、§8.2 web）：电脑上开一个局域网里的网页服务，
  // 手机 / 平板的浏览器配对之后能在上面浏览和播放。只有 Windows 消费，别的平台
  // 透传。 ——

  /// 网页服务的缺省端口（`yinxiad` 用 8720，两个互不相干）。
  static const kDefaultWebPort = 8730;

  /// 网页服务开不开。缺省关——要在设置页「网页访问」卡里亲手打开（§23.3）。
  bool get webEnabled {
    final v = _group('web')['enabled'];
    return v is bool ? v : false;
  }

  set webEnabled(bool value) => _group('web')['enabled'] = value;

  /// 网页服务监听的端口。存了超出 1024–65535 的值按缺省算。
  int get webPort {
    final v = _group('web')['port'];
    return v is int && v >= 1024 && v <= 65535 ? v : kDefaultWebPort;
  }

  set webPort(int value) => _group('web')['port'] = value.clamp(1024, 65535);

  // —— 网络代理（FR-7.7，design.md §19.2 #23；§8.2 network.proxy）：Google 登录 /
  // Google Drive 在国内要代理。只管 Google Drive、百度网盘、WebDAV 这几条连接，
  // 不管在线歌词、在线曲源和 yinxiad 同步。每个账号还有自己的「走代理」开关
  //（存在核心的 accounts 表里，不在 config.json）。 ——

  /// 三选一（`network.proxy.mode`：system / manual / none）加手动模式的地址
  /// （`network.proxy.url`）。没存过 = 跟随系统；模式存了别的值也按跟随系统算。
  ProxySettings get proxySettings {
    final proxy = _group('network')['proxy'];
    final values = proxy is Map<String, dynamic> ? proxy : const {};
    for (final mode in ProxyMode.values) {
      if (mode.name == values['mode']) {
        return ProxySettings(mode: mode, url: values['url'] as String? ?? '');
      }
    }
    return const ProxySettings();
  }

  set proxySettings(ProxySettings value) {
    // 换回「跟随系统」/「不使用」时地址留在盘上，下次选回「手动填写」还在；
    // 地址里可能有密码，所以不跟着日志输出（ProxySettings.toString 不带它）。
    _group('network')['proxy'] = {'mode': value.mode.name, 'url': value.url};
  }

  /// 跨端 QQ 音乐下载器：首选音质（`flac` / `mp3_320` / `m4a_128`）。
  String get qqDownloadQuality {
    final v = _group('download')['qqQuality'];
    return v is String && v.isNotEmpty ? v : 'flac';
  }

  set qqDownloadQuality(String value) =>
      _group('download')['qqQuality'] = value;

  /// 跨端 QQ 音乐下载器：所选音质不可用时是否自动降级（缺省开）。
  bool get qqAutoDowngrade {
    final v = _group('download')['qqAutoDowngrade'];
    return v is bool ? v : true;
  }

  set qqAutoDowngrade(bool value) =>
      _group('download')['qqAutoDowngrade'] = value;

  /// 跨端 QQ 音乐下载器：是否一并下载/上传同名 `.lrc` 歌词（缺省开）。
  bool get qqDownloadLyrics {
    final v = _group('download')['qqDownloadLyrics'];
    return v is bool ? v : true;
  }

  set qqDownloadLyrics(bool value) =>
      _group('download')['qqDownloadLyrics'] = value;

  /// 跨端 QQ 音乐下载器：目标 Google Drive 目录不在音乐源里时自动加入（缺省开）。
  bool get qqAutoAddDriveSource {
    final v = _group('download')['qqAutoAddDriveSource'];
    return v is bool ? v : true;
  }

  set qqAutoAddDriveSource(bool value) =>
      _group('download')['qqAutoAddDriveSource'] = value;

  /// 跨端 QQ 音乐下载器：移动网络下暂缓自动上传大文件到 Google Drive（缺省开）。
  bool get qqWifiOnlyUpload {
    final v = _group('download')['qqWifiOnlyUpload'];
    return v is bool ? v : true;
  }

  set qqWifiOnlyUpload(bool value) =>
      _group('download')['qqWifiOnlyUpload'] = value;

  /// 跨端 QQ 音乐下载器：上次选中的保存位置（JSON 对象，按设备独立保存）。
  Map<String, dynamic>? get qqDownloadDestinationJson {
    final v = _group('download')['qqDestination'];
    return v is Map<String, dynamic>
        ? v
        : (v is Map ? Map<String, dynamic>.from(v) : null);
  }

  set qqDownloadDestinationJson(Map<String, dynamic>? value) {
    if (value == null) {
      _group('download').remove('qqDestination');
    } else {
      _group('download')['qqDestination'] = value;
    }
  }

  /// 落盘：交给 [AppConfigPersist]（临时文件 + rename 在 app_config_file.dart，
  /// §8.2）。只放在内存里的实例（测试、没有给 persist）是空操作。
  ///
  /// 返回 Future 只是沿用调用方的写法；原生那一支的 IO 是同步的：真异步 IO 在
  /// 列表页上次停在的滚动偏移（像素）。网页刷新或重新打开应用后恢复到上次浏览的
  /// 大概位置；不存在或非法按 0 算。
  double scrollOffsetFor(String key) {
    final map = _group('ui')['scrollOffsets'];
    if (map is! Map) return 0.0;
    final raw = map[key];
    if (raw is num && raw.isFinite && raw > 0) return raw.toDouble();
    return 0.0;
  }

  /// 记下某个列表页（如 `songs` / `favorites` / `playlist:<id>`）的滚动偏移，
  /// 最多保留最近访问的 24 个键（LRU 淘汰）防配置文件无限膨胀。
  void setScrollOffset(String key, double offset) {
    final ui = _group('ui');
    final raw = ui['scrollOffsets'];
    final map = raw is Map<String, dynamic>
        ? raw
        : (raw is Map ? Map<String, dynamic>.from(raw) : <String, dynamic>{});
    ui['scrollOffsets'] = map;
    final clamped = offset.isFinite && offset > 0 ? offset.round() : 0;
    map.remove(key);
    if (clamped <= 0) return;
    map[key] = clamped;
    while (map.length > 24) {
      map.remove(map.keys.first);
    }
  }

  /// testWidgets 的 FakeAsync 里永远悬着（§15.7 陷阱 4），widget 用例就没法断言
  /// 「点了保存 → 盘上真的有」；文件就几 KB，同步写不构成卡顿。
  Future<void> save() async {
    _persist?.call(_json);
  }
}

/// 主题模式（§8.2 `theme`）。名字就是线上值。
enum AppThemeMode { dark, light, system }

/// 远程流媒体音质策略（`playback.streamQuality`）。名字就是线上值。
enum StreamQualityMode { auto, saver, original }

/// 界面语言模式（`locale`）：跟随系统 + 14 种内建主流语言。
enum AppLocaleMode {
  system('system'),
  zhHans('zh-Hans'),
  zhHant('zh-Hant'),
  en('en'),
  ja('ja'),
  ko('ko'),
  es('es'),
  fr('fr'),
  de('de'),
  pt('pt'),
  ru('ru'),
  it('it'),
  vi('vi'),
  th('th'),
  id('id');

  const AppLocaleMode(this.code);

  /// 落盘进 config.json / localStorage 的稳定标识。
  final String code;

  static AppLocaleMode fromCode(String raw) {
    final norm = raw.trim().replaceAll('_', '-').toLowerCase();
    if (norm.isEmpty || norm == 'system') return AppLocaleMode.system;
    if (norm == 'zh-hant' ||
        norm == 'zh-tw' ||
        norm == 'zh-hk' ||
        norm == 'zh-mo') {
      return AppLocaleMode.zhHant;
    }
    if (norm == 'zh' ||
        norm == 'zh-hans' ||
        norm == 'zh-cn' ||
        norm == 'zh-sg') {
      return AppLocaleMode.zhHans;
    }
    final primary = norm.split('-').first;
    return switch (primary) {
      'en' => AppLocaleMode.en,
      'ja' => AppLocaleMode.ja,
      'ko' => AppLocaleMode.ko,
      'es' => AppLocaleMode.es,
      'fr' => AppLocaleMode.fr,
      'de' => AppLocaleMode.de,
      'pt' => AppLocaleMode.pt,
      'ru' => AppLocaleMode.ru,
      'it' => AppLocaleMode.it,
      'vi' => AppLocaleMode.vi,
      'th' => AppLocaleMode.th,
      'id' || 'in' => AppLocaleMode.id,
      _ => AppLocaleMode.system,
    };
  }
}

/// 同步模式（design.md §19.2 #24）。名字就是 `sync.mode` 的线上值。
enum SyncMode {
  off,
  mailbox,
  yinxiad,
}
