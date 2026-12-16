// §7.6 托盘的行为层：把 PlayerService 的状态翻成托盘菜单/提示文字，把
// 菜单点击翻回播放器动作，以及「关窗 → 缩到托盘」的判定。原生调用全经
// [DesktopHost]，这一层不碰 channel，用例拿假 host 就能全测。
//
// 托盘菜单（自上而下）：显示音匣 / 播放|暂停 / 上一首 / 下一首 / — / 退出。
// 播放|暂停按当前状态二选一（loading 算在播：点下去是暂停的意思）；
// 队列空时后三项置灰。提示文字：没在播 = 「音匣」；在播 = 「标题 - 艺术家」
// 换行「音匣」。
library;

import 'dart:async';

import 'package:yinxia/l10n/yx_l10n.dart';

import '../config/app_config.dart';
import '../core/models/track.dart';
import '../playback/player_service.dart';
import 'desktop_host.dart';

/// 菜单项 id（线上值 = 枚举序号）。
enum TrayAction { show, toggle, previous, next, quit }

/// 托盘提示的上限：NOTIFYICONDATAW.szTip 是 128 个 wchar 含结尾 0。
const trayTooltipMax = 127;

/// 托盘提示文字。Dart 字符串的 length 就是 UTF-16 码元数，和 szTip 的
/// 计量一致；超长截标题那段并补省略号，不切断代理对。
String trayTooltip(Track? track) {
  final app = yxTr('音匣');
  if (track == null) return app;
  final tail = '\n$app';
  var head =
      track.artist.isEmpty ? track.title : '${track.title} - ${track.artist}';
  final room = trayTooltipMax - tail.length;
  if (head.length > room) {
    var cut = room - 1;
    final last = head.codeUnitAt(cut - 1);
    if (last >= 0xD800 && last <= 0xDBFF) cut--; // 高代理不落单
    head = '${head.substring(0, cut)}…';
  }
  return '$head$tail';
}

class TrayController {
  TrayController({
    required this.host,
    required this.player,
    required this.onQuit,
  });

  final DesktopHost host;
  final PlayerService player;

  /// 菜单「退出」：壳的 Ctrl+Q 同一条路（收尾 + 删图标 + exit）。
  final Future<void> Function() onQuit;

  StreamSubscription<int>? _menuSub;
  bool _iconShown = false;
  String _tooltip = trayTooltip(null);

  /// 菜单上次推过去时的状态（播放中？有队列？）。没变就不重推——
  /// 进度 tick 每秒好几次 notifyListeners，不能每次都跨 channel。
  (bool, bool)? _menuState;

  /// 图标真的挂上了（关窗进托盘的前提）。
  bool get iconShown => _iconShown;

  Future<void> start() async {
    if (!host.supported) return;
    _menuSub = host.menuSelections.listen(_onMenu);
    player.addListener(_onPlayer);
    _iconShown = await host.showTray(_tooltip);
    await _pushMenu();
  }

  /// 换曲时由壳调（nowPlayingProvider 的监听）。
  Future<void> setNowPlaying(Track? track) async {
    final tooltip = trayTooltip(track);
    if (tooltip == _tooltip) return;
    _tooltip = tooltip;
    await host.setTooltip(tooltip);
  }

  /// 关窗请求（×/Alt+F4）的处置：开着 closeToTray 且托盘图标在，就藏窗口
  /// 并返回 true（壳据此回 AppExitResponse.cancel）；否则 false，照常退出。
  /// 第一次缩进托盘弹一次气泡，告诉用户歌还在放、去哪退出。
  Future<bool> hideToTray(AppConfig config) async {
    if (!_iconShown || !config.closeToTray) return false;
    await host.hideWindow();
    if (!config.trayHintShown) {
      config.trayHintShown = true;
      await config.save();
      await host.notify(
        yxTr('音匣仍在运行'),
        yxTr('关窗只是收进了托盘，播放不会中断。点托盘图标回到窗口，右键菜单里可以退出。'),
      );
    }
    return true;
  }

  /// 删图标、断监听。exit(0) 前必须走一遍（见 desktop_host.dart 的协议注）。
  Future<void> dispose() async {
    player.removeListener(_onPlayer);
    await _menuSub?.cancel();
    _menuSub = null;
    if (_iconShown) {
      _iconShown = false;
      await host.removeTray();
    }
  }

  bool get _playing =>
      player.status == PlayerStatus.playing ||
      player.status == PlayerStatus.loading;

  void _onPlayer() {
    if (_menuState != (_playing, player.queueIds.isNotEmpty)) {
      unawaited(_pushMenu());
    }
  }

  Future<void> _pushMenu() {
    final playing = _playing;
    final hasQueue = player.queueIds.isNotEmpty;
    _menuState = (playing, hasQueue);
    return host.setMenu([
      TrayMenuItem(TrayAction.show.index, yxTr('显示音匣')),
      TrayMenuItem(TrayAction.toggle.index, playing ? yxTr('暂停') : yxTr('播放'),
          enabled: hasQueue),
      TrayMenuItem(TrayAction.previous.index, yxTr('上一首'), enabled: hasQueue),
      TrayMenuItem(TrayAction.next.index, yxTr('下一首'), enabled: hasQueue),
      const TrayMenuItem.separator(),
      TrayMenuItem(TrayAction.quit.index, yxTr('退出')),
    ]);
  }

  void _onMenu(int id) {
    if (id < 0 || id >= TrayAction.values.length) return;
    switch (TrayAction.values[id]) {
      case TrayAction.show:
        unawaited(host.showWindow());
      case TrayAction.toggle:
        unawaited(player.toggle());
      case TrayAction.previous:
        unawaited(player.previous());
      case TrayAction.next:
        unawaited(player.next());
      case TrayAction.quit:
        unawaited(onQuit());
    }
  }
}
