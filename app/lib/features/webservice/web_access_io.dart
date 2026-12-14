// 网页访问接到 App 上的原生那一支（design.md §23.5、§23.8 第 7 步）：
// 把 WebService 要的几样东西从 App 这边接好——
//   - 音频在哪：桌面的 trackPathResolver（和桌面播同一套解析，§19.8.2）；
//   - 歌词：桌面播放页的 lyricsProvider（改过的 → 本地 → 在线，§6.2），转成
//     网页服务要的 JSON；
//   - 数据目录：`app.info` 的 dataDir（核心起来之后才有）；
//   - 写操作之后：戳同步触发器（§19.2 #12）。
// app.info 和歌词这两个 provider 都是 autoDispose 的，没人盯着时 future 可能
// 永远不回，所以读之前先挂一个监听把它按住、读完再放（design.md §15.7 陷阱 16）。
// 只有 Windows 上才会构造控制器；别的原生平台 provider 回 null。
import 'dart:async';

import 'package:flutter/foundation.dart' show debugPrint;
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app_version.dart';
import '../../config/providers.dart';
import '../../core/models/lyrics.dart';
import '../../features/library/providers.dart' show coreClientProvider;
import '../../features/settings/providers.dart' show appInfoProvider;
import '../../platform/yx_platform.dart';
import '../../playback/lyrics_provider.dart' show lyricsProvider;
import '../../playback/track_path_resolver.dart' show trackPathResolverProvider;
import '../sync/sync_trigger_provider.dart' show syncTriggerProvider;
import 'web_access_controller.dart';

/// 这个平台上有没有网页访问：只有 Windows 有（手机上不开服务）。
bool get webAccessSupported => YxPlatform.isWindows;

Future<Map<String, dynamic>> _appInfo(ProviderContainer container) {
  final hold = container.listen(appInfoProvider, (_, __) {});
  return container.read(appInfoProvider.future).whenComplete(hold.close);
}

Future<Lyrics> _lyricsOf(ProviderContainer container, String trackId) {
  final hold = container.listen(lyricsProvider(trackId), (_, __) {});
  return container
      .read(lyricsProvider(trackId).future)
      .whenComplete(hold.close);
}

/// 网页访问的控制器。壳常驻期间只有一个；网页访问没开过时它也只是个空壳
/// （服务没起）。不是 autoDispose——服务要在设置页关掉之后继续跑。
final webAccessControllerProvider = Provider<WebAccessController?>((ref) {
  if (!webAccessSupported) return null;
  final container = ref.container;
  final config = ref.watch(appConfigProvider);
  return WebAccessController(
    // 核心到开服务的时候才去拿：设置页的用例不注入核心，也要能画出这张卡。
    core: () => container.read(coreClientProvider),
    config: config,
    saveConfig: config.save,
    dataDir: () async {
      final dataDir = (await _appInfo(container))['dataDir'];
      return dataDir is String ? dataDir : null;
    },
    webRoot: defaultWebRoot(),
    appVersion: appVersion,
    audio: (trackId) => container.read(trackPathResolverProvider)(trackId),
    lyrics: (trackId) async {
      final lyrics = await _lyricsOf(container, trackId);
      return lyrics.isEmpty ? null : lyrics.toJson();
    },
    onWrite: (_) => container.read(syncTriggerProvider).bump(),
  );
});

/// App 启动、核心起来之后调：配置里 `web.enabled` 开着才监听。关着时连控制器
/// 都不构造——现有用户（没人开过网页访问）的行为一个字节都不变。
void startWebAccessOnLaunch(WidgetRef ref) {
  if (!ref.read(appConfigProvider).webEnabled) return;
  final controller = ref.read(webAccessControllerProvider);
  if (controller == null) return;
  unawaited(controller.start().catchError((Object error) {
    debugPrint('网页访问：启动时没能开起来：$error');
  }));
}

/// 退出路径里调（`app_shell.dart` 的 `_shutdown`，关核心之前）：把服务收掉，
/// 浏览器那边的连接跟着断。控制器从没构造过时什么都不做。
Future<void> stopWebAccessOnQuit(WidgetRef ref) async {
  final container = ProviderScope.containerOf(ref.context, listen: false);
  if (!container.exists(webAccessControllerProvider)) return;
  await container.read(webAccessControllerProvider)?.stop();
}
