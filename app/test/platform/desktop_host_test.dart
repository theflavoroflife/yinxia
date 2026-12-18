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
      const StandardMethodCodec()
          .encodeMethodCall(const MethodCall('menuSelected', 3)),
      (_) {},
    );
    await Future<void>.delayed(Duration.zero);
    expect(got, [3]);
    await sub.cancel();
  });

  test('setMedia 走 media 方法，参数是整份状态（§7.7）', () async {
    await host.setMedia(const MediaState(
      status: MediaStatus.playing,
      trackId: 't-1',
      title: '晴天',
      artist: '周杰伦',
      album: '叶惠美',
      coverPath: r'C:\c\a.jpg',
      canPrevious: true,
      canNext: true,
      isFavorite: true,
      positionMs: 1500,
      durationMs: 269000,
    ));
    expect(calls.single.method, 'media');
    expect(calls.single.arguments, {
      'status': 'playing',
      'trackId': 't-1',
      'title': '晴天',
      'artist': '周杰伦',
      'album': '叶惠美',
      'coverPath': r'C:\c\a.jpg',
      'canPrevious': true,
      'canNext': true,
      'isFavorite': true,
      'positionMs': 1500,
      'durationMs': 269000,
      'rate': 1.0,
    });
  });

  Future<void> fromNative(String method, Object? args) =>
      messenger.handlePlatformMessage(
        'yinxia/desktop',
        const StandardMethodCodec().encodeMethodCall(MethodCall(method, args)),
        (_) {},
      );

  test('原生 mediaButton 按名字进 mediaButtons 流；不认识的名字丢掉', () async {
    final got = <MediaButton>[];
    final sub = host.mediaButtons.listen(got.add);
    for (final name in [
      'play',
      'pause',
      'stop',
      'next',
      'previous',
      'favorite',
      'fastForward',
      'channelUp'
    ]) {
      await fromNative('mediaButton', name);
    }
    await Future<void>.delayed(Duration.zero);
    expect(got, [
      MediaButton.play,
      MediaButton.pause,
      MediaButton.stop,
      MediaButton.next,
      MediaButton.previous,
      MediaButton.favorite,
    ]);
    await sub.cancel();
  });

  test('原生 mediaSeek 进 mediaSeeks 流；参数类型不对丢掉', () async {
    final got = <int>[];
    final sub = host.mediaSeeks.listen(got.add);
    await fromNative('mediaSeek', 42000);
    await fromNative('mediaSeek', '42000');
    await Future<void>.delayed(Duration.zero);
    expect(got, [42000]);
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

  test('Android 形态（只有媒体那一半）：托盘调用不发，media / moveTaskToBack 照发', () async {
    final android =
        DesktopHost(channel: channel, supported: false, mediaSupported: true);
    await android.showTray('x');
    await android.hideWindow();
    expect(calls, isEmpty);
    await android.setMedia(MediaState.closed);
    await android.moveTaskToBack();
    // 发现页「查看来源」/ 授权页也从这一个原生端打开（§7.2 的 openSourcePage）。
    // 原生回 null（这里的假 messenger）按「没打开」算。
    expect(await android.openUrl(Uri.parse('https://archive.org/details/abc')),
        isFalse);
    expect(calls.map((c) => c.method), ['media', 'moveTaskToBack', 'openUrl']);
    expect(calls.last.arguments, {'url': 'https://archive.org/details/abc'});
  });
}
