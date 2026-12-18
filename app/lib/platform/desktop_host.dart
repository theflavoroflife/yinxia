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
//     media       {status, trackId, title, artist, album, coverPath,
//                  canPrevious, canNext, isFavorite, positionMs, durationMs,
//                  rate}
//                                     §7.7 系统媒体控制（SMTC）的整份状态。
//                                     status ∈ playing/paused/stopped/closed，
//                                     closed = 从系统媒体浮窗里撤下、媒体键
//                                     不再归我们；coverPath 空串 = 无封面
//   原生 → Dart
//     menuSelected  id(int)           右键菜单点了哪项
//     mediaButton   name(String)      媒体键 / 浮窗按钮：play/pause/stop/
//                                     next/previous/favorite（别的按钮原生直接丢）
//     mediaSeek     positionMs(int)   浮窗进度条拖动（Win11 才有进度条）
//     audioDeviceChanged {}            默认音频输出设备变了（拔耳机等，FR-5.6；Windows，
//                                     iOS 上拔耳机 / 断蓝牙也发这一条，只在播放中发）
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
//   桌面悬浮歌词（Windows，design.md §7.8；原生在 runner/floating_lyrics.cpp）：
//     floatingLyricsShow {x, y, locked, dualLine, fontSize}   显示悬浮歌词窗口。
//                                     x / y 是左上角的屏幕位置（物理像素），小于 0
//                                     = 默认位置。返回 bool：原生端支持不支持
//     floatingLyricsHide {}           收起
//     floatingLyricsLine {text, sub}  现在唱的那一句（和可选的第二行）；两个都是
//                                     空串 = 没有可显示的，窗口全透明
//     floatingLyricsProgress {played} 逐字上色到第几个 UTF-16 码元；负数 = 整句
//                                     一个颜色
//     floatingLyricsOptions {locked, dualLine, fontSize}
//                                     改设置（设置页改的）
//   原生 → Dart
//     floatingLyricsClosed {}        用户在悬浮歌词的菜单里点了「关闭」
//     floatingLyricsOptions {locked, dualLine, fontSize}
//                                     用户在那个窗口上改了设置（菜单、双击锁定）
//     floatingLyricsMoved {x, y}     用户把那个窗口拖走了（物理像素）
//   托盘左键单击、第二个实例启动都由原生直接唤回窗口，不经 Dart。
//   已知页面（音乐源的授权页，design.md §19.5.3 / §19.6；发现页「查看来源」的
//   曲源页面，§7.2）：
//     openGoogleAuthorization {url}  用系统浏览器打开 Google 的授权页；地址必须
//                                     以 accounts.google.com 的授权前缀打头
//     openUrl {url}                  通用的那一个：地址必须以白名单里的前缀打头
//                                     （Google 授权页、百度设备页、jamendo.com、
//                                     archive.org，见 openUrl 的注释）。返回 bool：
//                                     打开了没有（地址不对 / 没有浏览器 = false）
//   下载页（§6.5）：
//     openQqMusicDownloader {executable, directory}
//                                     在单独的窗口里打开用户选定的下载器：装了
//                                     Windows Terminal 就在里面开，没装才退回传统
//                                     控制台；窗口标题和音匣里那个对话框同名。
//                                     返回 bool：启动了没有。
//
// 所有调用对「没有原生端」静默：widget 用例（没注册 handler →
// MissingPluginException）和非 Windows 平台走同一条「什么都不做」的路，
// 调用方不用到处判平台。
//
// Android（§18.7）和 iOS（§20.4）复用这个 channel 的 media / mediaButton /
// mediaSeek 三项，另加 moveTaskToBack 和 openUrl：
// 原生端分别是 android/.../MediaBridge.kt（MediaSession + 前台服务的通知栏/锁屏
// 卡片）和 ios/Runner/MediaBridge.swift（AVAudioSession + MPNowPlayingInfoCenter +
// MPRemoteCommandCenter），协议一字不改，MediaControlsController 三个平台共用。
// iOS 上拔耳机走 audioDeviceChanged（那边没有别的设备通知可发）。
library;

import 'dart:async';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'package:yinxia/l10n/yx_l10n.dart';

import 'web_media_session.dart';
import 'yx_platform.dart';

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
enum MediaButton { play, pause, stop, next, previous, favorite }

/// `media` 调用的整份参数。值类型：控制层拿它去重（没变就不跨 channel）。
@immutable
class MediaState {
  const MediaState({
    required this.status,
    this.trackId = '',
    this.title = '',
    this.artist = '',
    this.album = '',
    this.coverPath = '',
    this.canPrevious = false,
    this.canNext = false,
    this.isFavorite = false,
    this.positionMs = 0,
    this.durationMs = 0,
    this.rate = 1.0,
  });

  static const closed = MediaState(status: MediaStatus.closed);

  final MediaStatus status;

  /// 当前曲目的稳定标识（空串 = 试听流或未知）：供 Android MediaMetadata /
  /// iOS MPNowPlayingInfoCenter 明确识别切歌并刷新锁屏卡片与封面。
  final String trackId;
  final String title;
  final String artist;
  final String album;

  /// 封面图片的绝对路径（网页端为可访问的图片 URL）；空串 = 没有。
  final String coverPath;
  final bool canPrevious;
  final bool canNext;

  /// 当前曲目是否已收藏（Android 锁屏自定义按钮 / iOS likeCommand 星星状态）。
  final bool isFavorite;
  final int positionMs;
  final int durationMs;

  /// 播放速度。Android 的 MediaSession 拿它外推进度条（不给的话 2× 时通知栏
  /// 进度走得比声音慢一半，每次校准就跳一下）；Windows 端不读。
  final double rate;

  MediaState withPosition(int positionMs) => MediaState(
        status: status,
        trackId: trackId,
        title: title,
        artist: artist,
        album: album,
        coverPath: coverPath,
        canPrevious: canPrevious,
        canNext: canNext,
        isFavorite: isFavorite,
        positionMs: positionMs,
        durationMs: durationMs,
        rate: rate,
      );

  Map<String, Object> toMap() => {
        'status': status.name,
        'trackId': trackId,
        'title': title,
        'artist': artist,
        'album': album,
        'coverPath': coverPath,
        'canPrevious': canPrevious,
        'canNext': canNext,
        'isFavorite': isFavorite,
        'positionMs': positionMs,
        'durationMs': durationMs,
        'rate': rate,
      };

  @override
  bool operator ==(Object other) =>
      other is MediaState &&
      other.status == status &&
      other.trackId == trackId &&
      other.title == title &&
      other.artist == artist &&
      other.album == album &&
      other.coverPath == coverPath &&
      other.canPrevious == canPrevious &&
      other.canNext == canNext &&
      other.isFavorite == isFavorite &&
      other.positionMs == positionMs &&
      other.durationMs == durationMs &&
      other.rate == rate;

  @override
  int get hashCode => Object.hash(
      status,
      trackId,
      title,
      artist,
      album,
      coverPath,
      canPrevious,
      canNext,
      isFavorite,
      positionMs,
      durationMs,
      rate);

  @override
  String toString() => 'MediaState(${toMap()})';
}

/// 桌面悬浮歌词的几个开关（design.md §7.8）：值类型，设置页 / 控制器和原生
/// 那边传来传去的都是它。
@immutable
class FloatingLyricsOptions {
  const FloatingLyricsOptions({
    this.locked = false,
    this.dualLine = true,
    this.fontSize = 44,
  });

  /// 锁定：鼠标点不到它（穿透到后面的窗口），也拖不动。在它上面双击切换。
  final bool locked;

  /// 显示第二行（这一句的译文，没有译文就是下一句）。
  final bool dualLine;

  /// 主行字号（逻辑像素）。原生菜单给的是 小 32 / 中 44 / 大 56。
  final double fontSize;

  FloatingLyricsOptions copyWith({
    bool? locked,
    bool? dualLine,
    double? fontSize,
  }) =>
      FloatingLyricsOptions(
        locked: locked ?? this.locked,
        dualLine: dualLine ?? this.dualLine,
        fontSize: fontSize ?? this.fontSize,
      );

  Map<String, Object> toMap() => {
        'locked': locked,
        'dualLine': dualLine,
        'fontSize': fontSize,
      };

  @override
  bool operator ==(Object other) =>
      other is FloatingLyricsOptions &&
      other.locked == locked &&
      other.dualLine == dualLine &&
      other.fontSize == fontSize;

  @override
  int get hashCode => Object.hash(locked, dualLine, fontSize);

  @override
  String toString() => 'FloatingLyricsOptions(${toMap()})';
}

class DesktopHost {
  DesktopHost({MethodChannel? channel, bool? supported, bool? mediaSupported})
      : _channel = channel ?? const MethodChannel('yinxia/desktop'),
        supported = supported ?? YxPlatform.isWindows,
        _channelMediaSupported = mediaSupported ??
            supported ??
            (YxPlatform.isWindows || YxPlatform.isAndroid || YxPlatform.isIOS),
        _webMedia = WebMediaSession() {
    _useWebMedia = !_channelMediaSupported &&
        mediaSupported == null &&
        supported == null &&
        _webMedia.supported;
    this.mediaSupported = _channelMediaSupported || _useWebMedia;
    if (this.supported || _channelMediaSupported) {
      _channel.setMethodCallHandler(_onCall);
    }
    if (_useWebMedia) {
      _webMedia.attach(
        onButton: (name) {
          final button = MediaButton.values.asNameMap()[name];
          if (button != null && !_mediaButtons.isClosed) {
            _mediaButtons.add(button);
          }
        },
        onSeek: (positionMs) {
          if (!_mediaSeeks.isClosed) _mediaSeeks.add(positionMs);
        },
      );
    }
  }

  final MethodChannel _channel;
  final bool _channelMediaSupported;
  final WebMediaSession _webMedia;
  late final bool _useWebMedia;

  /// 有没有托盘这回事（目前只有 Windows）。false 时一切调用都是空操作，
  /// 「关窗进托盘」也不生效——没有托盘可回来的话藏起窗口就是丢了它。
  final bool supported;

  /// 有没有系统媒体控制（§7.7）：Windows 的 SMTC，Android 的 MediaSession +
  /// 通知栏 / 锁屏卡片（§18.7，MediaBridge.kt），iOS 的锁屏 / 控制中心 / 耳机
  /// 线控（§20.4，MediaBridge.swift），以及网页端的 navigator.mediaSession。
  late final bool mediaSupported;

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

  final _floatingLyricsClosed = StreamController<void>.broadcast();

  /// 桌面悬浮歌词：用户在它自己的菜单里点了「关闭」（§7.8）。
  Stream<void> get floatingLyricsClosed => _floatingLyricsClosed.stream;

  final _floatingLyricsOptions =
      StreamController<FloatingLyricsOptions>.broadcast();

  /// 桌面悬浮歌词：用户在那个窗口上改了设置（右键菜单、双击锁定）。
  Stream<FloatingLyricsOptions> get floatingLyricsOptions =>
      _floatingLyricsOptions.stream;

  final _floatingLyricsMoved = StreamController<({int x, int y})>.broadcast();

  /// 桌面悬浮歌词：用户把那个窗口拖走了（物理像素，屏幕坐标）。
  Stream<({int x, int y})> get floatingLyricsMoved =>
      _floatingLyricsMoved.stream;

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
      case 'floatingLyricsClosed':
        _floatingLyricsClosed.add(null);
      case 'floatingLyricsOptions' when args is Map:
        _floatingLyricsOptions.add(FloatingLyricsOptions(
          locked: args['locked'] == true,
          dualLine: args['dualLine'] != false,
          fontSize: switch (args['fontSize']) {
            num value when value > 0 => value.toDouble(),
            _ => 44,
          },
        ));
      case 'floatingLyricsMoved' when args is Map:
        _floatingLyricsMoved.add((
          x: (args['x'] as num?)?.toInt() ?? -1,
          y: (args['y'] as num?)?.toInt() ?? -1,
        ));
    }
    return null;
  }

  Future<T?> _invoke<T>(String method,
      [Map<String, Object>? args, bool media = false]) async {
    if (!(media ? _channelMediaSupported : supported)) return null;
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
  Future<void> setMedia(MediaState state) async {
    if (_useWebMedia) {
      _webMedia.update(state.toMap());
      return;
    }
    await _invoke<void>('media', state.toMap(), true);
  }

  /// Android 首页按返回（§18.7）：整个任务退到后台，不销毁 Activity——
  /// Flutter 引擎跟着 Activity 走，销毁了正在放的歌就停了。和媒体控制
  /// 同一个原生端（MediaBridge.kt），所以按 [mediaSupported] 放行；Windows
  /// 那边没实现，调了也只是 MissingPlugin 被吞掉，壳只在 Android 上调。
  Future<void> moveTaskToBack() => _invoke<void>('moveTaskToBack', null, true);

  /// 在系统浏览器里打开一个已知的页面：授权页（design.md §19.5.3 落地注：
  /// 百度网盘设备码授权页 `https://openapi.baidu.com/device`、Google 的授权页）
  /// 和发现页「查看来源」的曲源页面（Jamendo、Internet Archive，§7.2）。原生端
  /// 只放行这几个已知的地址前缀，别的网址一律 invalid_url → 这里回 false；
  /// 没有浏览器能接（Android 上没装浏览器）也回 false，调用方据此提示「请手动
  /// 打开 …」。三个原生端都实现了，按 [mediaSupported] 放行（Windows 的 runner、
  /// Android 的 MediaBridge.kt、iOS 的 MediaBridge.swift）；白名单三端各有一份，
  /// 改了一起改。
  Future<bool> openUrl(Uri url) async =>
      await _invoke<bool>('openUrl', {'url': '$url'}, true) ?? false;

  /// 打开随包的 QQ 音乐下载器（[executable] 是它自带的 `python.exe`，[directory]
  /// 是下载目录）。有 Windows Terminal 时在里面开一个新窗口，鼠标能点、放大窗口
  /// 也不会碰到传统控制台的崩溃（design.md §6.5）；没装才退回传统控制台。
  /// 只有 Windows 的 runner 实现，返回 false 表示没启动起来。
  Future<bool> openQqMusicDownloader(
          String executable, String directory) async =>
      await _invoke<bool>('openQqMusicDownloader', {
        'executable': executable,
        'directory': directory,
      }) ??
      false;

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

  // —— 桌面悬浮歌词（design.md §7.8）。只有 Windows 的 runner 实现；别处一律
  // 「不支持」（show 回 false，其余调用被吞掉）。——

  /// 悬浮歌词窗口右键菜单的文字。原生那边不留任何用户可见的字符串。
  static Map<String, String> get floatingLyricsLabels => {
        'lockLabel': yxTr('锁定歌词'),
        'dualLineLabel': yxTr('双行显示'),
        'smallLabel': yxTr('字号：小'),
        'mediumLabel': yxTr('字号：中'),
        'largeLabel': yxTr('字号：大'),
        'closeLabel': yxTr('关闭桌面歌词'),
      };

  /// 把悬浮歌词窗口显示出来。[x]、[y] 是它左上角的屏幕位置（物理像素），
  /// 小于 0 = 默认位置（水平居中、屏幕偏下）。返回原生端支持不支持。
  Future<bool> showFloatingLyrics({
    required int x,
    required int y,
    required FloatingLyricsOptions options,
  }) async =>
      await _invoke<bool>('floatingLyricsShow', {
        'x': x,
        'y': y,
        ...options.toMap(),
        ...floatingLyricsLabels,
      }) ??
      false;

  Future<void> hideFloatingLyrics() => _invoke<void>('floatingLyricsHide');

  /// 现在唱的那一句：[text] 是原文，[sub] 是下面那行（译文，或者下一句）。
  /// 两个都是空串 = 没有可显示的（间奏、没有歌词），窗口变成全透明。
  Future<void> setFloatingLyricsLine({
    required String text,
    String sub = '',
  }) =>
      _invoke<void>('floatingLyricsLine', {'text': text, 'sub': sub});

  /// 逐字上色进行到 [text] 的第几个 UTF-16 码元（可以是小数）。负数 = 这一句
  /// 没有逐字时间，整句一个颜色。
  Future<void> setFloatingLyricsProgress(double played) =>
      _invoke<void>('floatingLyricsProgress', {'played': played});

  Future<void> setFloatingLyricsOptions(FloatingLyricsOptions options) =>
      _invoke<void>('floatingLyricsOptions', options.toMap());
}

/// 进程里唯一的一份（channel handler 只能挂一个）。用例 override 成
/// 记账的假实现（test/fake_desktop_host.dart）。
final desktopHostProvider = Provider<DesktopHost>((ref) => DesktopHost());
