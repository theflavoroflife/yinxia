// 桌面壳的原生能力（§7.6 托盘）：托盘图标 / 托盘菜单 / 隐藏与唤回主窗口。
// 原生一半在 windows/runner/desktop_host.cpp，两边靠 MethodChannel
// `yinxia/desktop` 说话，不引第三方插件——要的就这几个 Win32 调用，自己
// 写比追插件版本省心，单实例唤回也只能在 runner 里做。
//
// 协议（参数都是 Map，键名即下表）：
//   Dart → 原生
//     showTray    {tooltip}           加图标；返回 bool（Explorer 没起来时
//                                     false，原生在 TaskbarCreated 时补加）
//     removeTray  {}                  删图标（exit(0) 前必须调，否则通知区
//                                     留一个鼠标划过才消失的幽灵图标）
//     setTooltip  {tooltip}           ≤127 个 UTF-16 码元，原生截断兜底
//     setMenu     {items: [{id, label, enabled} | {separator: true}]}
//     notify      {title, body}       气泡（Win10 起显示成通知横幅）
//     hideWindow / showWindow {}
//     media       {status, title, artist, album, coverPath, canPrevious,
//                  canNext, positionMs, durationMs, rate}
//                                     §7.7 系统媒体控制（SMTC）的整份状态。
//                                     status ∈ playing/paused/stopped/closed，
//                                     closed = 从系统媒体浮窗里撤下、媒体键
//                                     不再归我们；coverPath 空串 = 无封面
//   原生 → Dart
//     menuSelected  id(int)           右键菜单点了哪项
//     mediaButton   name(String)      媒体键 / 浮窗按钮：play/pause/stop/
//                                     next/previous（别的按钮原生直接丢）
//     mediaSeek     positionMs(int)   浮窗进度条拖动（Win11 才有进度条）
//     audioDeviceChanged {}            默认音频输出设备变了（拔耳机等，FR-5.6；仅 Windows）
//     windowMaximized maximized(bool)  窗口在「最大化 / 不是」之间切换了（自绘标题栏）
//   自绘标题栏（Windows，design.md §7.1 落地注；原生在 runner/window_frame.cpp）：
//     setWindowFrame {enabled}         客户区铺满整个窗口、顶栏由 Flutter 画，还是
//                                     回到系统标题栏。返回 bool：原生端支持不支持
//                                     （不支持 / 没原生端 = false）
//     setCaptionRegions {height, exclusions:[[l,t,r,b],…]}
//                                     顶栏那一条有多高（逻辑像素）、里面哪些地方
//                                     要留给自己点（搜索框、按钮）；其余部分拖动
//                                     窗口、双击最大化、右键出系统菜单
//     minimizeWindow / toggleMaximizeWindow / closeWindow {}
//                                     自绘的三个窗口按钮。close 发的就是系统标题栏
//                                     × 那条 WM_CLOSE：关窗缩托盘照常生效
//   托盘左键单击、第二个实例启动都由原生直接唤回窗口，不经 Dart。
//
// 所有调用对「没有原生端」静默：widget 用例（没注册 handler →
// MissingPluginException）和非 Windows 平台走同一条「什么都不做」的路，
// 调用方不用到处判平台。
//
// Android（§18.7）复用这个 channel 的 media / mediaButton / mediaSeek 三项：
// 原生端是 android/.../MediaBridge.kt（MediaSession + 前台服务的通知栏/锁屏
// 卡片），协议一字不改，MediaControlsController 两个平台共用。
library;

import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

/// 托盘菜单的一项。[separator] 为 true 时其余字段无意义。
class TrayMenuItem {
  const TrayMenuItem(this.id, this.label, {this.enabled = true})
      : separator = false;

  const TrayMenuItem.separator()
      : id = -1,
        label = '',
        enabled = false,
        separator = true;

  final int id;
  final String label;
  final bool enabled;
  final bool separator;

  Map<String, Object> toMap() => separator
      ? const {'separator': true}
      : {'id': id, 'label': label, 'enabled': enabled};
}

/// 系统媒体浮窗里显示的播放状态。[closed] = 撤下会话（启动时没东西可播、
/// 退出前）。
enum MediaStatus { playing, paused, stopped, closed }

/// 系统那边按下的媒体按钮（线上值 = 枚举名）。
enum MediaButton { play, pause, stop, next, previous }

/// `media` 调用的整份参数。值类型：控制层拿它去重（没变就不跨 channel）。
@immutable
class MediaState {
  const MediaState({
    required this.status,
    this.title = '',
    this.artist = '',
    this.album = '',
    this.coverPath = '',
    this.canPrevious = false,
    this.canNext = false,
    this.positionMs = 0,
    this.durationMs = 0,
    this.rate = 1.0,
  });

  static const closed = MediaState(status: MediaStatus.closed);

  final MediaStatus status;
  final String title;
  final String artist;
  final String album;

  /// 封面图片的绝对路径；空串 = 没有。
  final String coverPath;
  final bool canPrevious;
  final bool canNext;
  final int positionMs;
  final int durationMs;

  /// 播放速度。Android 的 MediaSession 拿它外推进度条（不给的话 2× 时通知栏
  /// 进度走得比声音慢一半，每次校准就跳一下）；Windows 端不读。
  final double rate;

  MediaState withPosition(int positionMs) => MediaState(
        status: status,
        title: title,
        artist: artist,
        album: album,
        coverPath: coverPath,
        canPrevious: canPrevious,
        canNext: canNext,
        positionMs: positionMs,
        durationMs: durationMs,
        rate: rate,
      );

  Map<String, Object> toMap() => {
        'status': status.name,
        'title': title,
        'artist': artist,
        'album': album,
        'coverPath': coverPath,
        'canPrevious': canPrevious,
        'canNext': canNext,
        'positionMs': positionMs,
        'durationMs': durationMs,
        'rate': rate,
      };

  @override
  bool operator ==(Object other) =>
      other is MediaState &&
      other.status == status &&
      other.title == title &&
      other.artist == artist &&
      other.album == album &&
      other.coverPath == coverPath &&
      other.canPrevious == canPrevious &&
      other.canNext == canNext &&
      other.positionMs == positionMs &&
      other.durationMs == durationMs &&
      other.rate == rate;

  @override
  int get hashCode => Object.hash(status, title, artist, album, coverPath,
      canPrevious, canNext, positionMs, durationMs, rate);

  @override
  String toString() => 'MediaState(${toMap()})';
}

class DesktopHost {
  DesktopHost({MethodChannel? channel, bool? supported, bool? mediaSupported})
      : _channel = channel ?? const MethodChannel('yinxia/desktop'),
        supported = supported ?? Platform.isWindows,
        mediaSupported = mediaSupported ??
            supported ??
            (Platform.isWindows || Platform.isAndroid) {
    if (this.supported || this.mediaSupported) {
      _channel.setMethodCallHandler(_onCall);
    }
  }

  final MethodChannel _channel;

  /// 有没有托盘这回事（目前只有 Windows）。false 时一切调用都是空操作，
  /// 「关窗进托盘」也不生效——没有托盘可回来的话藏起窗口就是丢了它。
  final bool supported;

  /// 有没有系统媒体控制（§7.7）：Windows 的 SMTC，Android 的 MediaSession +
  /// 通知栏 / 锁屏卡片（§18.7，MediaBridge.kt）。Android 上只有这一半——同一
  /// 个 channel，原生端只认 media，托盘那几个调用压根不会发过去。
  final bool mediaSupported;

  final _menuSelections = StreamController<int>.broadcast();

  /// 托盘菜单被点的项 id。
  Stream<int> get menuSelections => _menuSelections.stream;

  final _mediaButtons = StreamController<MediaButton>.broadcast();

  /// 媒体键 / 系统媒体浮窗上按下的按钮。
  Stream<MediaButton> get mediaButtons => _mediaButtons.stream;

  final _mediaSeeks = StreamController<int>.broadcast();

  /// 系统媒体浮窗请求跳到的位置（毫秒）。
  Stream<int> get mediaSeeks => _mediaSeeks.stream;

  final _audioDeviceChanges = StreamController<void>.broadcast();

  /// 默认音频输出设备变了（FR-5.6：拔耳机 / 插耳机 / 用户切换）。Windows
  /// 的 MMDevice 通知（runner/audio_devices.cpp）；Android 不发这个。
  Stream<void> get audioDeviceChanges => _audioDeviceChanges.stream;

  final _windowMaximized = StreamController<bool>.broadcast();

  /// 自绘标题栏：窗口在「最大化 / 不是」之间切换了（Windows）。标题栏中间
  /// 那个按钮据此在「最大化 / 还原」之间换。
  Stream<bool> get windowMaximized => _windowMaximized.stream;

  Future<Object?> _onCall(MethodCall call) async {
    final args = call.arguments;
    switch (call.method) {
      case 'menuSelected' when args is int:
        _menuSelections.add(args);
      case 'mediaButton' when args is String:
        final button = MediaButton.values.asNameMap()[args];
        if (button != null) _mediaButtons.add(button);
      case 'mediaSeek' when args is int:
        _mediaSeeks.add(args);
      case 'audioDeviceChanged':
        _audioDeviceChanges.add(null);
      case 'windowMaximized' when args is bool:
        _windowMaximized.add(args);
    }
    return null;
  }

  Future<T?> _invoke<T>(String method,
      [Map<String, Object>? args, bool media = false]) async {
    if (!(media ? mediaSupported : supported)) return null;
    try {
      return await _channel.invokeMethod<T>(method, args);
    } on MissingPluginException {
      return null; // 测试环境 / 没有原生端。
    } on PlatformException catch (e) {
      debugPrint('desktop.$method 失败：$e');
      return null;
    }
  }

  /// 加托盘图标。返回是否真的加上了。
  Future<bool> showTray(String tooltip) async =>
      await _invoke<bool>('showTray', {'tooltip': tooltip}) ?? false;

  Future<void> removeTray() => _invoke<void>('removeTray');

  Future<void> setTooltip(String tooltip) =>
      _invoke<void>('setTooltip', {'tooltip': tooltip});

  Future<void> setMenu(List<TrayMenuItem> items) => _invoke<void>('setMenu', {
        'items': [for (final i in items) i.toMap()]
      });

  Future<void> notify(String title, String body) =>
      _invoke<void>('notify', {'title': title, 'body': body});

  Future<void> hideWindow() => _invoke<void>('hideWindow');

  Future<void> showWindow() => _invoke<void>('showWindow');

  /// 把系统媒体浮窗的状态整份推过去（§7.7）。
  Future<void> setMedia(MediaState state) =>
      _invoke<void>('media', state.toMap(), true);

  /// Android 首页按返回（§18.7）：整个任务退到后台，不销毁 Activity——
  /// Flutter 引擎跟着 Activity 走，销毁了正在放的歌就停了。和媒体控制
  /// 同一个原生端（MediaBridge.kt），所以按 [mediaSupported] 放行；Windows
  /// 那边没实现，调了也只是 MissingPlugin 被吞掉，壳只在 Android 上调。
  Future<void> moveTaskToBack() => _invoke<void>('moveTaskToBack', null, true);

  // —— 自绘标题栏（design.md §7.1 落地注，2026-12-02）。只有 Windows 的 runner
  // 实现；别处一律「不支持」。——

  /// 自绘标题栏开（客户区铺满窗口、顶栏由 Flutter 画）还是关（系统标题栏）。
  /// 返回原生端支持不支持：不支持时 Dart 这边就不画窗口按钮。
  Future<bool> setWindowFrame(bool enabled) async =>
      await _invoke<bool>('setWindowFrame', {'enabled': enabled}) ?? false;

  /// 告诉原生顶栏那一条（[height] 逻辑像素高）里哪些地方要留给自己点
  /// （[exclusions]，相对 Flutter 视图左上角）；其余地方拖动窗口、双击最大化。
  Future<void> setCaptionRegions({
    required double height,
    required List<Rect> exclusions,
  }) =>
      _invoke<void>('setCaptionRegions', {
        'height': height,
        'exclusions': [
          for (final r in exclusions) [r.left, r.top, r.right, r.bottom],
        ],
      });

  Future<void> minimizeWindow() => _invoke<void>('minimizeWindow');

  Future<void> toggleMaximizeWindow() => _invoke<void>('toggleMaximizeWindow');

  /// 等同于点系统标题栏的 ×：走同一条关窗路（缩托盘与否由 §7.6 决定）。
  Future<void> closeWindow() => _invoke<void>('closeWindow');
}

/// 进程里唯一的一份（channel handler 只能挂一个）。用例 override 成
/// 记账的假实现（test/fake_desktop_host.dart）。
final desktopHostProvider = Provider<DesktopHost>((ref) => DesktopHost());
