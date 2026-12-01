// DesktopHost 的记账假件（§7.6 托盘、§7.7 系统媒体控制的用例用）：不碰
// MethodChannel，调用按顺序记进 [calls]，菜单/媒体键可以手工触发
// [select] / [press] / [seekTo]。
import 'dart:async';

import 'package:yinxia/platform/desktop_host.dart';

class FakeDesktopHost extends DesktopHost {
  FakeDesktopHost({super.supported = true});

  /// 依次记下的调用（方法名，参数）。
  final calls = <(String, Map<String, Object>?)>[];

  /// showTray 的返回值（Explorer 没起来时原生给 false）。
  bool trayResult = true;

  final _menu = StreamController<int>.broadcast();

  @override
  Stream<int> get menuSelections => _menu.stream;

  /// 模拟用户在托盘菜单点了 [id]。
  void select(int id) => _menu.add(id);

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
  Future<void> setMenu(List<TrayMenuItem> items) => _record(
      'setMenu', {'items': [for (final i in items) i.toMap()]});

  @override
  Future<void> notify(String title, String body) => _record(
      'notify', {'title': title, 'body': body});

  @override
  Future<void> hideWindow() => _record('hideWindow');

  @override
  Future<void> showWindow() => _record('showWindow');

  @override
  Future<void> setMedia(MediaState state) async {
    media.add(state);
    await _record('media', state.toMap());
  }
}
