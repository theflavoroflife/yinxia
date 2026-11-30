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
//   原生 → Dart
//     menuSelected  id(int)           右键菜单点了哪项
//   托盘左键单击、第二个实例启动都由原生直接唤回窗口，不经 Dart。
//
// 所有调用对「没有原生端」静默：widget 用例（没注册 handler →
// MissingPluginException）和非 Windows 平台走同一条「什么都不做」的路，
// 调用方不用到处判平台。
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

class DesktopHost {
  DesktopHost({MethodChannel? channel, bool? supported})
      : _channel = channel ?? const MethodChannel('yinxia/desktop'),
        supported = supported ?? Platform.isWindows {
    if (this.supported) {
      _channel.setMethodCallHandler(_onCall);
    }
  }

  final MethodChannel _channel;

  /// 有没有托盘这回事（目前只有 Windows）。false 时一切调用都是空操作，
  /// 「关窗进托盘」也不生效——没有托盘可回来的话藏起窗口就是丢了它。
  final bool supported;

  final _menuSelections = StreamController<int>.broadcast();

  /// 托盘菜单被点的项 id。
  Stream<int> get menuSelections => _menuSelections.stream;

  Future<Object?> _onCall(MethodCall call) async {
    if (call.method == 'menuSelected' && call.arguments is int) {
      _menuSelections.add(call.arguments as int);
    }
    return null;
  }

  Future<T?> _invoke<T>(String method, [Map<String, Object>? args]) async {
    if (!supported) return null;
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

  Future<void> setMenu(List<TrayMenuItem> items) => _invoke<void>(
      'setMenu', {'items': [for (final i in items) i.toMap()]});

  Future<void> notify(String title, String body) =>
      _invoke<void>('notify', {'title': title, 'body': body});

  Future<void> hideWindow() => _invoke<void>('hideWindow');

  Future<void> showWindow() => _invoke<void>('showWindow');
}

/// 进程里唯一的一份（channel handler 只能挂一个）。用例 override 成
/// 记账的假实现（test/fake_desktop_host.dart）。
final desktopHostProvider = Provider<DesktopHost>((ref) => DesktopHost());
