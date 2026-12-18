// AppShell 级 widget 用例共用：把 playerServiceProvider 换成假后端的
// PlayerService（状态机本体在 player_service_test 里测；这里只需要壳能
// 挂上播放栏而不碰 media_kit——Player 构造在测试环境里起不来）。
// appConfigProvider 一并给一份不落盘的 AppConfig。
//
/// 要断言「点了之后播放器收到什么」的用例直接拿 [FakePlayer] 自己拼
/// overrides（discover 试听 / 播放栏的用例都这么干）。
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'package:yinxia/config/app_config.dart';
import 'package:yinxia/config/providers.dart';
import 'package:yinxia/playback/player_providers.dart';
import 'package:yinxia/features/library/providers.dart'
    show folderWatcherProvider;
import 'package:yinxia/features/sources/remote_scan_scheduler_provider.dart'
    show remoteScanSchedulerProvider;
import 'package:yinxia/playback/player_service.dart';

import 'playback/fake_audio_backend.dart';

/// 一个假播放器：假后端 + 空操作的持久化桩。
///
/// [paths] 给得出路径的曲目才「在库里」——默认全不在（resolvePath →
/// null，PlayerService 走「通知 + 自动下一首」分支）。
class FakePlayer {
  FakePlayer({String? Function(String id)? paths}) {
    service = PlayerService(
      backend: backend,
      recordPlay: (_) async {},
      savePosition: (_, __) async {},
      persistSession: (_) async {},
      resolvePath: (id) async => paths?.call(id),
    );
  }

  late final PlayerService service;
  final FakeAudioBackend backend = FakeAudioBackend();

  List<Override> get overrides => [
        playerServiceProvider.overrideWith((ref) => service),
        sleepTimerProvider.overrideWith((ref) => SleepTimerController(service)),
        // load() 是文件 IO：测试实例连文件都没有（save 是空操作）。
        appConfigProvider.overrideWithValue(AppConfig.forTesting()),
        // 壳会 watch 监视文件夹与远程自动扫描的 provider：真表会挂定时器、
        // 留下 pending timer；用例里一律不建（要测调度器的用例自己 override）。
        folderWatcherProvider.overrideWithValue(null),
        remoteScanSchedulerProvider.overrideWithValue(null),
      ];

  /// 同上，但把 forTesting 的 AppConfig 换成调用方给的（要真文件落盘的
  /// 用例用，比如转码对话框的「默认值/写回 config.json」）。
  List<Override> overridesWith(AppConfig config) => [
        playerServiceProvider.overrideWith((ref) => service),
        sleepTimerProvider.overrideWith((ref) => SleepTimerController(service)),
        appConfigProvider.overrideWithValue(config),
        folderWatcherProvider.overrideWithValue(null),
        remoteScanSchedulerProvider.overrideWithValue(null),
      ];
}

/// pumpWidget 的 overrides 里拼上这两个就能挂 AppShell。
List<Override> fakePlayerOverrides() => FakePlayer().overrides;
