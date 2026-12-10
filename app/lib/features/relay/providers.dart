// 跨设备播放接力（design.md §21）的 Riverpod 层。
//
// 只在网盘投递箱模式下存在：接力随设备卡片 device.yxs 走，自建服务器（yinxiad）
// 那条路上没有放它的地方（§21.5）。和 mailboxEngineProvider 一样是跟着
// appConfigProvider 建的——设置页切换同步模式之后 invalidate 这一组时它跟着重建。
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../config/app_config.dart';
import '../../config/providers.dart' show appConfigProvider;
import '../../playback/player_providers.dart' show playerServiceProvider;
import '../sync/providers.dart'
    show mailboxEngineProvider, mailboxRepositoryProvider, syncTriggerProvider;
import 'relay_controller.dart';

/// 退出收尾在壳里做（app_shell.dart）。只有网盘投递箱模式下才有值。
final relayControllerProvider = ChangeNotifierProvider<RelayController?>((ref) {
  if (ref.watch(appConfigProvider).syncMode != SyncMode.mailbox) return null;
  final engine = ref.watch(mailboxEngineProvider);
  final controller = RelayController(
    store: ref.watch(mailboxRepositoryProvider),
    player: ref.read(playerServiceProvider),
    autoSyncMinutes: () => ref.read(appConfigProvider).syncAutoSyncMinutes,
    // 本机的播放状态跟着「播放记录不上传」走（design.md §13.1）：正在听什么比
    // 历史记录更私密。别的设备的记录不受这个开关影响，照样能接力过来。
    sharing: () => ref.read(appConfigProvider).syncShareHistory,
    syncSoon: () => ref.read(syncTriggerProvider).bump(),
    syncNow: engine == null ? null : () => engine.syncOnce(),
    relayPublishedAt: () => engine?.relayPublishedAt ?? 0,
  );
  controller.attach(engine?.rounds);
  // 不用自己 ref.onDispose(controller.dispose)：ChangeNotifierProvider 在自己
  // 被丢弃（换同步模式、换引擎）时会调 controller.dispose()，再调一次会撞断言。
  return controller;
});
