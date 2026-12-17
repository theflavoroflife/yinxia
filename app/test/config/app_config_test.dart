// §8.2 config.json 的 typed 存取：默认值补齐 / 回写 / 未知字段透传 /
// 坏文件回退。纯 Dart 用例（文件 IO 走 systemTemp），任何机器都能跑。
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

import 'package:yinxia/config/app_config.dart';
import 'package:yinxia/config/app_config_file.dart';
import 'package:yinxia/core/net/proxy.dart';
import 'package:yinxia/playback/playback_queue.dart';
import 'package:yinxia/playback/player_service.dart' show kMaxCrossfadeSeconds;

void main() {
  late Directory dir;

  setUp(() {
    dir = Directory.systemTemp.createTempSync('yinxia_config_test_');
  });

  tearDown(() {
    try {
      dir.deleteSync(recursive: true);
    } on FileSystemException {
      // Windows 上句柄偶尔没松开，systemTemp 自己会清。
    }
  });

  String configPath() => '${dir.path}${Platform.pathSeparator}config.json';

  /// 写一份原始 JSON 再 load。
  Future<AppConfig> loadRaw(String json) async {
    File(configPath()).writeAsStringSync(json);
    return await loadAppConfig(dir.path);
  }

  test('没有文件：全部字段给默认值', () async {
    final config = await loadAppConfig(dir.path);

    expect(config.version, 1);
    expect(config.volume, 0.65);
    expect(config.playMode, PlayMode.repeatAll);
    expect(config.playbackRate, 1.0);
    expect(config.syncServer, '');
    expect(config.syncToken, '');
    expect(config.syncDeviceName, '音匣');
    expect(config.syncLastSyncAt, 0);
    expect(config.syncAutoSync, isTrue);
    expect(config.syncAutoSyncMinutes, 15);
    expect(config.syncCarryPlaylists, isEmpty);
    expect(config.syncMode, SyncMode.off);
    expect(config.syncShareHistory, isTrue);
    expect(config.playbackFade, Platform.isWindows);
    expect(config.playbackCrossfade, 0); // 缺省关
    expect(config.playbackPauseOnUnplug, isTrue);
    expect(config.theme, AppThemeMode.light); // 没存过 = 浅色
    expect(config.playbackGapless, isTrue);
    expect(config.eqEnabled, isFalse);
    expect(config.eqGains, List.filled(7, 0.0));
    expect(config.lastTrackId, '');
    expect(config.lastPositionMs, 0);
    expect(config.scanOnStart, isTrue);
    expect(config.downloadDir, '');
    expect(config.offlineCacheDir, '');
    expect(config.downloadConcurrency, isNull);
    expect(config.downloadQualityTier, 'losslessFirst');
    expect(config.transcodeFfmpeg, '');
    expect(config.transcodeFormat, 'flac');
    expect(config.transcodeQuality, '320k');
    expect(config.transcodeJobs, 4);
    expect(config.jamendoClientId, '');
    expect(config.proxySettings, const ProxySettings()); // 缺省跟随系统
    expect(config.mergeDuplicateTracks, isTrue);
    expect(config.cacheAutoOnPlay, isTrue);
    expect(config.webEnabled, isFalse); // 网页访问缺省关（design.md §23.3）
    expect(config.webPort, 8730);
    expect(
      config.cacheMaxBytes,
      Platform.isAndroid || Platform.isIOS
          ? 2 * 1024 * 1024 * 1024
          : 8 * 1024 * 1024 * 1024,
    );
  });

  test('主题：存过的照旧（老配置里的 dark 也算选过），没存过和不认识的值用浅色', () async {
    // 从没点过主题菜单的配置里没有 theme。
    final legacy = await loadRaw('{"version": 1}');
    expect(legacy.theme, AppThemeMode.light);

    final chosen = await loadRaw('{"version": 1, "theme": "dark"}');
    expect(chosen.theme, AppThemeMode.dark);

    final system = await loadRaw('{"version": 1, "theme": "system"}');
    expect(system.theme, AppThemeMode.system);

    final broken = await loadRaw('{"version": 1, "theme": "blue"}');
    expect(broken.theme, AppThemeMode.light);
  });

  test('离线缓存目录和下载目录分别保存，恢复默认不改下载目录', () async {
    final config = await loadAppConfig(dir.path);
    config.downloadDir = '${dir.path}/下载';
    config.offlineCacheDir = '${dir.path}/离线音乐';
    await config.save();

    final reloaded = await loadAppConfig(dir.path);
    expect(reloaded.offlineCacheDir, config.offlineCacheDir);
    expect(reloaded.downloadDir, config.downloadDir);
    reloaded.offlineCacheDir = '';
    await reloaded.save();
    final reset = await loadAppConfig(dir.path);
    expect(reset.offlineCacheDir, isEmpty);
    expect(reset.downloadDir, config.downloadDir);
  });

  test('坏 JSON：默认值照跑（配置坏了不挡启动）', () async {
    final config = await loadRaw('这不是 JSON');

    expect(config.volume, 0.65);
    expect(config.scanOnStart, isTrue);
    // 第一次 save 把文件修回来。
    config.volume = 0.5;
    await config.save();
    final reloaded = await loadAppConfig(dir.path);
    expect(reloaded.volume, 0.5);
  });

  test('同步模式：老配置按有没有配对过推；网盘模式的间隔缺省 5、下限 2（§19.2 #12 / #24）', () async {
    // 老配置没有 mode 键：配对过 yinxiad 的取 yinxiad，其余 off。
    expect((await loadRaw('{"version":1,"sync":{"token":"tok"}}')).syncMode,
        SyncMode.yinxiad);
    expect(
        (await loadRaw('{"version":1,"sync":{"server":"http://nas:8720"}}'))
            .syncMode,
        SyncMode.off);
    // 写了就以写的为准。
    final mailbox =
        await loadRaw('{"version":1,"sync":{"mode":"mailbox","token":"tok"}}');
    expect(mailbox.syncMode, SyncMode.mailbox);
    expect(mailbox.syncAutoSyncMinutes, 1440);
    mailbox.syncAutoSyncMinutes = 1;
    expect(mailbox.syncAutoSyncMinutes, 2);
    mailbox.syncAutoSyncMinutes = 3;
    expect(mailbox.syncAutoSyncMinutes, 3);
    mailbox.syncMode = SyncMode.off;
    expect(mailbox.syncAutoSyncMinutes, 15, reason: '服务器模式不吃 3 这种值');
    mailbox.syncShareHistory = false;
    // 「退出同步后留下的目录清理过没有」缺省否：升级前退出过、还没清理的要看得到入口。
    expect(mailbox.syncLeftoverCleaned, isFalse);
    mailbox.syncLeftoverCleaned = true;
    await mailbox.save();
    final reloaded = await loadAppConfig(dir.path);
    expect(reloaded.syncMode, SyncMode.off);
    expect(reloaded.syncShareHistory, isFalse);
    expect(reloaded.syncLeftoverCleaned, isTrue);
  });

  test('写盘后重新读入，各字段都读得回来', () async {
    final config = await loadAppConfig(dir.path);
    config.volume = 0.8;
    config.playMode = PlayMode.shuffle;
    config.playbackRate = 1.25;
    config.syncServer = 'http://nas:8720';
    config.syncToken = 'tok';
    config.syncDeviceName = '书房';
    config.syncLastSyncAt = 1700000000000;
    config.syncAutoSync = false;
    config.syncAutoSyncMinutes = 60;
    config.syncCarryPlaylists = ['p1', 'p2'];
    config.playbackFade = true;
    config.playbackCrossfade = 5;
    config.playbackPauseOnUnplug = false;
    expect(config.toggleCarryPlaylist('p2'), isFalse);
    config.theme = AppThemeMode.light;
    config.playbackGapless = false;
    config.eqEnabled = true;
    config.eqGains = [3, -1, 0, 0, 0, 2, -12];
    config.setLastSession('track-42', 65000,
        queueIds: ['track-41', 'track-42'], queueIndex: 1);
    config.scanOnStart = false;
    config.downloadDir = 'D:\\Music';
    config.downloadConcurrency = 5;
    config.downloadQualityTier = 'compact';
    config.transcodeFfmpeg = 'C:\\tools\\ffmpeg.exe';
    config.transcodeFormat = 'mp3';
    config.transcodeQuality = '256k';
    config.transcodeJobs = 2;
    config.jamendoClientId = 'abc123';
    await config.save();

    final reloaded = await loadAppConfig(dir.path);
    expect(reloaded.volume, 0.8);
    expect(reloaded.playMode, PlayMode.shuffle);
    expect(reloaded.playbackRate, 1.25);
    expect(reloaded.syncServer, 'http://nas:8720');
    expect(reloaded.syncToken, 'tok');
    expect(reloaded.syncDeviceName, '书房');
    expect(reloaded.syncLastSyncAt, 1700000000000);
    expect(reloaded.syncAutoSync, isFalse);
    expect(reloaded.syncAutoSyncMinutes, 60);
    expect(reloaded.syncCarryPlaylists, ['p1']);
    expect(reloaded.syncMode, SyncMode.yinxiad);
    expect(reloaded.playbackFade, isTrue);
    expect(reloaded.playbackCrossfade, 5);
    expect(reloaded.playbackPauseOnUnplug, isFalse);
    expect(reloaded.theme, AppThemeMode.light);
    expect(reloaded.playbackGapless, isFalse);
    expect(reloaded.eqEnabled, isTrue);
    expect(reloaded.eqGains, [3.0, -1.0, 0.0, 0.0, 0.0, 2.0, -12.0]);
    expect(reloaded.lastTrackId, 'track-42');
    expect(reloaded.lastQueueIds, ['track-41', 'track-42']);
    expect(reloaded.lastQueueIndex, 1);
    expect(reloaded.lastPositionMs, 65000);
    expect(reloaded.scanOnStart, isFalse);
    expect(reloaded.downloadDir, 'D:\\Music');
    expect(reloaded.downloadConcurrency, 5);
    expect(reloaded.downloadQualityTier, 'compact');
    expect(reloaded.transcodeFfmpeg, 'C:\\tools\\ffmpeg.exe');
    expect(reloaded.transcodeFormat, 'mp3');
    expect(reloaded.transcodeQuality, '256k');
    expect(reloaded.transcodeJobs, 2);
    expect(reloaded.jamendoClientId, 'abc123');
  });

  test('未知字段和同组兄弟键透传保留（前向兼容）', () async {
    final config = await loadRaw(jsonEncode({
      'version': 1,
      'theme': 'dark',
      'futureKey': {'x': 1},
      'sources': {
        'jamendo': {'enabled': true, 'clientId': ''},
        'archive': {'clientId': 'zzz'},
      },
      'download': {'wifiOnly': true, 'quotaBytes': null},
    }));

    config.jamendoClientId = 'abc';
    config.downloadConcurrency = 3;
    await config.save();

    final raw = jsonDecode(File(configPath()).readAsStringSync())
        as Map<String, dynamic>;
    // 未知键原样在。
    expect(raw['theme'], 'dark');
    expect(raw['futureKey'], {'x': 1});
    // 同组兄弟键没被挤掉。
    expect(raw['sources']['jamendo']['enabled'], isTrue);
    expect(raw['sources']['archive']['clientId'], 'zzz');
    expect(raw['download']['wifiOnly'], isTrue);
    expect(raw['download']['quotaBytes'], isNull);
    // 新写的值也在。
    expect(raw['sources']['jamendo']['clientId'], 'abc');
    expect(raw['download']['concurrency'], 3);
  });

  test('类型不对/范围不对：回默认值而不是抛', () async {
    final config = await loadRaw(jsonEncode({
      'version': 1,
      'volume': 'loud',
      'scanOnStart': 'yes',
      'download': {'concurrency': 'many', 'qualityTier': 3},
      'transcode': {'jobs': -2, 'format': true},
      'sources': 'nope',
      'playback': {'crossfade': '3s'},
    }));

    expect(config.volume, 0.65);
    expect(config.scanOnStart, isTrue);
    expect(config.downloadConcurrency, isNull);
    expect(config.downloadQualityTier, 'losslessFirst');
    expect(config.transcodeJobs, 4);
    expect(config.transcodeFormat, 'flac');
    expect(config.jamendoClientId, '');
    expect(config.playbackCrossfade, 0);
  });

  test('交叉淡化秒数夹在 0..12：负数、超长、手改的坏值都不会把播放器带偏', () async {
    final config = await loadAppConfig(dir.path);
    config.playbackCrossfade = 30;
    expect(config.playbackCrossfade, kMaxCrossfadeSeconds);
    config.playbackCrossfade = -3;
    expect(config.playbackCrossfade, 0);

    final raw = await loadRaw(jsonEncode({
      'version': 1,
      'playback': {'crossfade': 99},
    }));
    expect(raw.playbackCrossfade, kMaxCrossfadeSeconds);
  });

  test('并发度夹在 1–6（核心的槽位范围）', () async {
    final config = await loadAppConfig(dir.path);
    config.downloadConcurrency = 9;
    expect(config.downloadConcurrency, 6);
    config.downloadConcurrency = 0;
    expect(config.downloadConcurrency, 1);
  });

  test('仅 Wi-Fi 下载：缺省开，写盘读得回来，坏值回默认', () async {
    final config = await loadAppConfig(dir.path);
    expect(config.downloadWifiOnly, isTrue);
    config.downloadWifiOnly = false;
    await config.save();
    expect((await loadAppConfig(dir.path)).downloadWifiOnly, isFalse);

    final bad = await loadRaw(jsonEncode({
      'version': 1,
      'download': {'wifiOnly': 'yes', 'qualityTier': 'compact'},
    }));
    expect(bad.downloadWifiOnly, isTrue);
    expect(bad.downloadQualityTier, 'compact'); // 同组兄弟键不受影响
  });

  test('曲源开关与优先级（FR-2.7）：缺省全开、缺省顺序，坏值宽容', () async {
    final config = await loadAppConfig(dir.path);
    expect(config.sourceEnabled('archive'), isTrue);
    expect(config.sourceOrder, ['jamendo', 'archive']);

    config.jamendoClientId = 'k';
    config.setSourceEnabled('archive', false);
    config.sourceOrder = ['archive', 'jamendo'];
    await config.save();
    final back = await loadAppConfig(dir.path);
    expect(back.sourceEnabled('archive'), isFalse);
    expect(back.sourceOrder, ['archive', 'jamendo']);
    expect(back.jamendoClientId, 'k'); // 同组兄弟键不受影响

    // 未知 id 丢掉、重复去掉、漏掉的按缺省顺序补在后面；enabled 坏值回开。
    final bad = await loadRaw(jsonEncode({
      'version': 1,
      'sources': {
        'order': ['nope', 'archive', 'archive', 3],
        'jamendo': {'enabled': 'no'},
      },
    }));
    expect(bad.sourceOrder, ['archive', 'jamendo']);
    expect(bad.sourceEnabled('jamendo'), isTrue);
  });

  test('forTesting：save 是空操作，不碰任何文件', () async {
    final config = AppConfig.forTesting();
    config.volume = 0.9;
    await config.save();
    expect(File(configPath()).existsSync(), isFalse);
  });

  test('网络代理（design.md §19.2 #23）：缺省跟随系统，落盘读回，不认识的值回跟随系统', () async {
    final config = await loadAppConfig(dir.path);
    config.proxySettings =
        const ProxySettings(mode: ProxyMode.manual, url: '127.0.0.1:7890');
    await config.save();
    final saved = jsonDecode(File(configPath()).readAsStringSync())
        as Map<String, dynamic>;
    expect(saved['network'], {
      'proxy': {'mode': 'manual', 'url': '127.0.0.1:7890'}
    });
    final reloaded = await loadAppConfig(dir.path);
    expect(reloaded.proxySettings,
        const ProxySettings(mode: ProxyMode.manual, url: '127.0.0.1:7890'));

    // 坏值：不认识的模式、地址不是字符串。network 下的其他键原样留着。
    final bad = await loadRaw(
        '{"version":1,"network":{"proxy":{"mode":"socks","url":7},"keep":1}}');
    expect(bad.proxySettings, const ProxySettings());
    bad.proxySettings = const ProxySettings(mode: ProxyMode.none);
    await bad.save();
    final kept = jsonDecode(File(configPath()).readAsStringSync())
        as Map<String, dynamic>;
    expect(kept['network'], {
      'proxy': {'mode': 'none', 'url': ''},
      'keep': 1
    });
  });

  test('网页访问（design.md §23.3）：开关缺省关、端口缺省 8730，落盘读得回来，坏值回默认', () async {
    final config = await loadAppConfig(dir.path);
    config.webEnabled = true;
    config.webPort = 9000;
    await config.save();
    final saved = jsonDecode(File(configPath()).readAsStringSync())
        as Map<String, dynamic>;
    expect(saved['web'], {'enabled': true, 'port': 9000});
    final reloaded = await loadAppConfig(dir.path);
    expect(reloaded.webEnabled, isTrue);
    expect(reloaded.webPort, 9000);

    // 坏值：端口不在 1024–65535 里按缺省算；开关不是 bool 按关算。同组里别的键留着。
    final bad = await loadRaw(
        '{"version":1,"web":{"enabled":"yes","port":80,"keep":1}}');
    expect(bad.webEnabled, isFalse);
    expect(bad.webPort, 8730);
    bad.webPort = 70000;
    expect(bad.webPort, 65535);
    bad.webPort = 1;
    expect(bad.webPort, 1024);
    bad.webEnabled = true;
    await bad.save();
    final kept = jsonDecode(File(configPath()).readAsStringSync())
        as Map<String, dynamic>;
    expect(kept['web'], {'enabled': true, 'port': 1024, 'keep': 1});
  });

  group('歌词（在线歌词，design.md §6.2）', () {
    test('缺省：开着，两家都启用，顺序 QQ 音乐 → LRCLIB', () async {
      final config = await loadAppConfig(dir.path);
      expect(config.lyricsOnline, isTrue);
      expect(config.lyricsProviderEnabled('qq'), isTrue);
      expect(config.lyricsProviderEnabled('lrclib'), isTrue);
      expect(config.enabledLyricsProviders, ['qq', 'lrclib']);
      expect(config.lyricsProviderEnabled('不认识的一家'), isTrue); // 没设过就是开
    });

    test('开关落盘、读得回来', () async {
      final config = await loadAppConfig(dir.path);
      config.lyricsOnline = false;
      config.setLyricsProviderEnabled('lrclib', false);
      await config.save();

      final reloaded = await loadAppConfig(dir.path);
      expect(reloaded.lyricsOnline, isFalse);
      expect(reloaded.enabledLyricsProviders, ['qq']);
      expect(reloaded.lyricsProviderEnabled('lrclib'), isFalse);

      reloaded.setLyricsProviderEnabled('lrclib', true);
      reloaded.lyricsOnline = true;
      expect(reloaded.enabledLyricsProviders, ['qq', 'lrclib']);
    });

    test('坏值回缺省', () async {
      final config = await loadRaw(
          '{"version":1,"lyrics":{"online":"yes","qq":{"enabled":1},"lrclib":{"enabled":false}}}');
      expect(config.lyricsOnline, isTrue);
      expect(config.lyricsProviderEnabled('qq'), isTrue);
      expect(config.enabledLyricsProviders, ['qq']);
    });
  });

  group('纯模型（design.md §23.4）', () {
    test('fromJson：缺的键补默认值；save 把整份 JSON 交给 persist', () async {
      final saved = <Map<String, dynamic>>[];
      final config =
          AppConfig.fromJson({'version': 1, 'volume': 0.3}, persist: saved.add);

      expect(config.volume, 0.3);
      expect(config.theme, AppThemeMode.light); // 没给的键按默认值补

      config.volume = 0.9;
      await config.save();

      expect(saved, hasLength(1));
      expect(saved.single['volume'], 0.9);
      expect(saved.single['version'], 1);
    });

    test('不给 persist（测试实例）：save 是空操作，改动只在内存里', () async {
      final config = AppConfig.fromJson({'volume': 0.3});
      config.volume = 0.4;
      await config.save();
      expect(config.volume, 0.4);

      final testing = AppConfig.forTesting();
      testing.volume = 0.2;
      await testing.save();
      expect(testing.volume, 0.2);
    });
  });
}
