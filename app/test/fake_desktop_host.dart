// DesktopHost 的记账假件（§7.6 托盘、§7.7 系统媒体控制的用例用）：不碰
// MethodChannel，调用按顺序记进 [calls]，菜单/媒体键可以手工触发
// [select] / [press] / [seekTo]。
import 'dart:async';

import 'dart:ui' show Rect;

import 'package:yinxia/platform/desktop_host.dart';

class FakeDesktopHost extends DesktopHost {
  FakeDesktopHost({super.supported = true});

  /// 依次记下的调用（方法名，参数）。
  final calls = <(String, Map<String, Object>?)>[];

  /// showTray 的返回值（Explorer 没起来时原生给 false）。
  bool trayResult = true;

  /// setWindowFrame 的返回值：原生端支不支持自绘标题栏（§7.1 落地注）。
  /// 缺省 false——和没有原生端的用例一个表现（不画窗口按钮）。
  bool frameResult = false;

  final _menu = StreamController<int>.broadcast();

  @override
  Stream<int> get menuSelections => _menu.stream;

  /// 模拟用户在托盘菜单点了 [id]。
  void select(int id) => _menu.add(id);

  final _maximized = StreamController<bool>.broadcast();

  @override
  Stream<bool> get windowMaximized => _maximized.stream;

  /// 模拟窗口最大化 / 从最大化还原。
  void setMaximized(bool value) => _maximized.add(value);

  /// 最近一次 setCaptionRegions 报上去的区域 [l, t, r, b]（逻辑像素）。
  List<List<double>> get captionRegions {
    final args = lastArgs('setCaptionRegions');
    return [
      for (final r in (args?['exclusions'] as List? ?? const []))
        [for (final v in r as List) (v as num).toDouble()],
    ];
  }

  final _buttons = StreamController<MediaButton>.broadcast();
  final _seeks = StreamController<int>.broadcast();

  @override
  Stream<MediaButton> get mediaButtons => _buttons.stream;

  @override
  Stream<int> get mediaSeeks => _seeks.stream;

  final _devices = StreamController<void>.broadcast();

  @override
  Stream<void> get audioDeviceChanges => _devices.stream;

  /// 模拟拔耳机（默认输出设备变了）。
  void unplugAudio() => _devices.add(null);

  /// 模拟按了媒体键 / 系统媒体浮窗上的按钮。
  void press(MediaButton button) => _buttons.add(button);

  /// 模拟在系统媒体浮窗上拖进度条。
  void seekTo(int positionMs) => _seeks.add(positionMs);

  /// 依次推过来的媒体状态（§7.7）。
  final media = <MediaState>[];

  /// 最近一次 setMenu 的项（分隔符原样在内）。
  List<Map<String, Object>> get menu {
    final last = calls.lastWhere((c) => c.$1 == 'setMenu').$2!;
    return (last['items'] as List).cast<Map<String, Object>>();
  }

  /// 最近一次 setMenu 的「项 id → 标签」（分隔符不在内）。
  Map<int, String?> menuLabels() => {
        for (final i in menu)
          if (i['separator'] != true) i['id'] as int: i['label'] as String?,
      };

  Map<int, bool> menuEnabled() => {
        for (final i in menu)
          if (i['separator'] != true)
            i['id'] as int: (i['enabled'] as bool?) ?? true,
      };

  int count(String method) => calls.where((c) => c.$1 == method).length;

  Map<String, Object>? lastArgs(String method) {
    for (final c in calls.reversed) {
      if (c.$1 == method) return c.$2;
    }
    return null;
  }

  Future<void> close() async {
    await _menu.close();
    await _buttons.close();
    await _seeks.close();
    await _maximized.close();
    await _floatingClosed.close();
    await _floatingOptions.close();
    await _floatingMoved.close();
  }

  Future<void> _record(String method, [Map<String, Object>? args]) async =>
      calls.add((method, args));

  @override
  Future<bool> showTray(String tooltip) async {
    await _record('showTray', {'tooltip': tooltip});
    return trayResult;
  }

  @override
  Future<void> removeTray() => _record('removeTray');

  @override
  Future<void> setTooltip(String tooltip) =>
      _record('setTooltip', {'tooltip': tooltip});

  @override
  Future<void> setMenu(List<TrayMenuItem> items) => _record('setMenu', {
        'items': [for (final i in items) i.toMap()]
      });

  @override
  Future<void> notify(String title, String body) =>
      _record('notify', {'title': title, 'body': body});

  @override
  Future<void> hideWindow() => _record('hideWindow');

  @override
  Future<void> showWindow() => _record('showWindow');

  @override
  Future<void> setMedia(MediaState state) async {
    media.add(state);
    await _record('media', state.toMap());
  }

  // —— 自绘标题栏（§7.1 落地注）——

  @override
  Future<bool> setWindowFrame(bool enabled) async {
    await _record('setWindowFrame', {'enabled': enabled});
    return frameResult;
  }

  @override
  Future<void> setCaptionRegions({
    required double height,
    required List<Rect> exclusions,
  }) =>
      _record('setCaptionRegions', {
        'height': height,
        'exclusions': [
          for (final r in exclusions) [r.left, r.top, r.right, r.bottom],
        ],
      });

  @override
  Future<void> minimizeWindow() => _record('minimizeWindow');

  @override
  Future<void> toggleMaximizeWindow() => _record('toggleMaximizeWindow');

  @override
  Future<void> closeWindow() => _record('closeWindow');

  /// openUrl 的返回值：系统浏览器打没打开（缺省打开）。
  bool urlResult = true;

  @override
  Future<bool> openUrl(Uri url) async {
    await _record('openUrl', {'url': '$url'});
    return urlResult;
  }

  // —— 桌面悬浮歌词（design.md §7.8）——

  /// showFloatingLyrics 的返回值：原生端支不支持（缺省支持）。
  bool floatingResult = true;

  final _floatingClosed = StreamController<void>.broadcast();
  final _floatingOptions = StreamController<FloatingLyricsOptions>.broadcast();
  final _floatingMoved = StreamController<({int x, int y})>.broadcast();

  @override
  Stream<void> get floatingLyricsClosed => _floatingClosed.stream;

  @override
  Stream<FloatingLyricsOptions> get floatingLyricsOptions =>
      _floatingOptions.stream;

  @override
  Stream<({int x, int y})> get floatingLyricsMoved => _floatingMoved.stream;

  /// 模拟用户在悬浮歌词的菜单里点了「关闭」。
  void closeFloatingLyrics() => _floatingClosed.add(null);

  /// 模拟用户在那个窗口上改了选项（右键菜单、双击锁定）。
  void changeFloatingLyricsOptions(FloatingLyricsOptions options) =>
      _floatingOptions.add(options);

  /// 模拟用户把那个窗口拖到了别处。
  void moveFloatingLyrics(int x, int y) => _floatingMoved.add((x: x, y: y));

  /// 依次推过去的歌词行（text, sub）。
  List<(String, String)> get floatingLines => [
        for (final c in calls)
          if (c.$1 == 'floatingLyricsLine')
            (c.$2!['text'] as String, c.$2!['sub'] as String? ?? ''),
      ];

  /// 依次推过去的上色位置。
  List<double> get floatingProgress => [
        for (final c in calls)
          if (c.$1 == 'floatingLyricsProgress')
            (c.$2!['played'] as num).toDouble(),
      ];

  @override
  Future<bool> showFloatingLyrics({
    required int x,
    required int y,
    required FloatingLyricsOptions options,
  }) async {
    await _record('floatingLyricsShow', {
      'x': x,
      'y': y,
      ...options.toMap(),
      // 和真宿主一样把菜单文字一起发。
      ...DesktopHost.floatingLyricsLabels,
    });
    return floatingResult;
  }

  @override
  Future<void> hideFloatingLyrics() => _record('floatingLyricsHide');

  @override
  Future<void> setFloatingLyricsLine({
    required String text,
    String sub = '',
  }) =>
      _record('floatingLyricsLine', {'text': text, 'sub': sub});

  @override
  Future<void> setFloatingLyricsProgress(double played) =>
      _record('floatingLyricsProgress', {'played': played});

  @override
  Future<void> setFloatingLyricsOptions(FloatingLyricsOptions options) =>
      _record('floatingLyricsOptions', options.toMap());
}
