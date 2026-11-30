// DesktopHost 的 channel 协议（§7.6）：方法名/参数键名是 Dart 与
// windows/runner/desktop_host.cpp 之间的契约，这里用 flutter_test 的
// mock messenger 把两边的「线上格式」钉住。原生那一半不测，但改键名
// 会在这里先红。
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:yinxia/platform/desktop_host.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const channel = MethodChannel('yinxia/desktop');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  late List<MethodCall> calls;
  late DesktopHost host;

  setUp(() {
    calls = [];
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      return call.method == 'showTray' ? true : null;
    });
    host = DesktopHost(channel: channel, supported: true);
  });

  tearDown(() => messenger.setMockMethodCallHandler(channel, null));

  test('showTray 带 tooltip，返回值透传', () async {
    expect(await host.showTray('晴天\n音匣'), isTrue);
    expect(calls.single.method, 'showTray');
    expect(calls.single.arguments, {'tooltip': '晴天\n音匣'});
  });

  test('setMenu 把分隔符/启用态原样编码', () async {
    await host.setMenu([
      const TrayMenuItem(0, '显示音匣'),
      const TrayMenuItem(1, '播放', enabled: false),
      const TrayMenuItem.separator(),
    ]);
    expect(calls.single.method, 'setMenu');
    expect(calls.single.arguments, {
      'items': [
        {'id': 0, 'label': '显示音匣', 'enabled': true},
        {'id': 1, 'label': '播放', 'enabled': false},
        {'separator': true},
      ],
    });
  });

  test('其余方法都直达同名方法', () async {
    await host.setTooltip('音匣');
    await host.notify('标题', '正文');
    await host.hideWindow();
    await host.showWindow();
    await host.removeTray();
    expect(calls.map((c) => c.method), [
      'setTooltip',
      'notify',
      'hideWindow',
      'showWindow',
      'removeTray',
    ]);
    expect(calls[1].arguments, {'title': '标题', 'body': '正文'});
  });

  test('原生 menuSelected 进 menuSelections 流', () async {
    final got = <int>[];
    final sub = host.menuSelections.listen(got.add);
    await messenger.handlePlatformMessage(
      'yinxia/desktop',
      const StandardMethodCodec().encodeMethodCall(
          const MethodCall('menuSelected', 3)),
      (_) {},
    );
    await Future<void>.delayed(Duration.zero);
    expect(got, [3]);
    await sub.cancel();
  });

  test('没有原生端（MissingPluginException）时静默', () async {
    messenger.setMockMethodCallHandler(channel, null);
    expect(await host.showTray('x'), isFalse);
    await host.hideWindow(); // 不抛就算过
  });

  test('supported=false 时一个 channel 调用都不发', () async {
    final off = DesktopHost(channel: channel, supported: false);
    expect(await off.showTray('x'), isFalse);
    await off.setMenu(const []);
    expect(calls, isEmpty);
  });
}
