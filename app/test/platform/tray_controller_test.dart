// §7.6 托盘：提示文字、菜单内容/启用态、菜单点击 → 播放器动作、
// 关窗缩到托盘（含首次气泡）。原生那一半（desktop_host.cpp）不在这里
// 测——它只是把参数搬给 Shell_NotifyIcon。
import 'package:flutter_test/flutter_test.dart';

import 'package:yinxia/config/app_config.dart';
import 'package:yinxia/core/models/track.dart';
import 'package:yinxia/platform/tray_controller.dart';
import 'package:yinxia/playback/player_service.dart';

import '../fake_desktop_host.dart';
import '../playback/fake_audio_backend.dart';

/// 只要标题/艺术家够用的 Track（其余字段用不上）。
Track _track(String title, {String artist = ''}) => Track(
      id: 't1',
      rootId: 'r',
      path: 'a.flac',
      contentId: null,
      title: title,
      artist: artist,
      album: '',
      albumArtist: '',
      trackNo: null,
      discNo: null,
      year: null,
      genre: null,
      durationMs: 0,
      bitrate: null,
      sampleRate: null,
      channels: null,
      format: 'flac',
      size: 0,
      mtime: 0,
      coverId: null,
      sourceId: null,
      remoteId: null,
      addedAt: 0,
      rev: 0,
      updatedAt: 0,
      deletedAt: null,
    );

void main() {
  // FakeDesktopHost 继承的是真 DesktopHost，构造时会挂 MethodCallHandler；
  // 那要求 binding 已经在（测试里默认没起）。
  TestWidgetsFlutterBinding.ensureInitialized();

  group('trayTooltip', () {
    test('没在播只有应用名', () {
      expect(trayTooltip(null), '音匣');
    });

    test('在播是「标题 - 艺术家」+ 换行 + 应用名', () {
      expect(trayTooltip(_track('晴天', artist: '周杰伦')), '晴天 - 周杰伦\n音匣');
    });

    test('艺术家为空不挂一个孤零零的连字符', () {
      expect(trayTooltip(_track('晴天')), '晴天\n音匣');
    });

    test('超长截断到 szTip 上限（127 个 UTF-16 码元）并补省略号', () {
      final long = trayTooltip(_track('长' * 200, artist: '某' * 50));
      expect(long.length, lessThanOrEqualTo(trayTooltipMax));
      expect(long, endsWith('\n音匣'));
      expect(long, contains('…'));
      expect(long.contains('…\n'), isTrue, reason: '省略号后在标题末尾，不被切走');
    });

    test('截断不落单代理对（emoji 不被劈成半个）', () {
      // 每位 2 个码元，正好让切点落在一个 emoji 中间。
      final title = '😀' * 80;
      final text = trayTooltip(_track(title));
      expect(text.length, lessThanOrEqualTo(trayTooltipMax));
      // utf16 长度对得上说明没有孤立代理；再按 runes 解码不抛就够了。
      expect(text.runes.length, isPositive);
      final head = text.split('\n').first;
      expect(head, endsWith('…'));
      expect((head.length - 1).isEven, isTrue,
          reason: '省略号前全是双码元 emoji，奇数是劈开了');
    });
  });

  group('TrayController', () {
    late FakeDesktopHost host;
    late FakeAudioBackend backend;
    late PlayerService player;
    late AppConfig config;
    late bool quitCalled;

    TrayController build() => TrayController(
          host: host,
          player: player,
          onQuit: () async => quitCalled = true,
        );

    setUp(() {
      host = FakeDesktopHost();
      backend = FakeAudioBackend();
      quitCalled = false;
      config = AppConfig.forTesting();
      player = PlayerService(
        backend: backend,
        recordPlay: (_) async {},
        savePosition: (_, __) async {},
        persistSession: (_, __) async {},
        resolvePath: (id) async => '/music/$id.flac',
      );
    });

    tearDown(() async {
      player.dispose();
      await backend.close();
      await host.close();
    });

    test('start 加图标并把初始菜单推过去', () async {
      final tray = build();
      await tray.start();
      expect(host.count('showTray'), 1);
      expect(host.lastArgs('showTray')!['tooltip'], '音匣');
      expect(host.menuLabels(), {
        TrayAction.show.index: '显示音匣',
        TrayAction.toggle.index: '播放',
        TrayAction.previous.index: '上一首',
        TrayAction.next.index: '下一首',
        TrayAction.quit.index: '退出',
      });
      expect(tray.iconShown, isTrue);
    });

    test('空队列时播放相关项置灰，有队列且在播时播放变暂停', () async {
      final tray = build();
      await tray.start();
      expect(host.menuEnabled()[TrayAction.next.index], isFalse);

      await player.playQueue(['a', 'b']);
      // 状态变化是监听器异步推的。
      await Future<void>.delayed(Duration.zero);
      expect(host.menuLabels()[TrayAction.toggle.index], '暂停');
      expect(host.menuEnabled()[TrayAction.next.index], isTrue);

      await player.toggle(); // 暂停
      await Future<void>.delayed(Duration.zero);
      expect(host.menuLabels()[TrayAction.toggle.index], '播放');
    });

    test('进度 tick 不重推菜单（只在状态/队列变时）', () async {
      final tray = build();
      await tray.start();
      await player.playQueue(['a']);
      await Future<void>.delayed(Duration.zero);
      final before = host.count('setMenu');

      backend.tick(1000);
      backend.tick(2000);
      backend.tick(3000);
      await Future<void>.delayed(Duration.zero);
      expect(host.count('setMenu'), before);
    });

    test('换曲更新提示；同一首重复设不重复调', () async {
      final tray = build();
      await tray.start();
      await tray.setNowPlaying(_track('晴天', artist: '周杰伦'));
      expect(host.lastArgs('setTooltip')!['tooltip'], '晴天 - 周杰伦\n音匣');
      final n = host.count('setTooltip');
      await tray.setNowPlaying(_track('晴天', artist: '周杰伦'));
      expect(host.count('setTooltip'), n);

      await tray.setNowPlaying(null);
      expect(host.lastArgs('setTooltip')!['tooltip'], '音匣');
    });

    test('菜单点击转发到播放器与窗口', () async {
      final tray = build();
      await tray.start();
      await player.playQueue(['a', 'b']);
      await Future<void>.delayed(Duration.zero);

      host.select(TrayAction.show.index);
      await Future<void>.delayed(Duration.zero);
      expect(host.count('showWindow'), 1);

      host.select(TrayAction.next.index);
      await Future<void>.delayed(Duration.zero);
      expect(backend.opened.length, 2, reason: '下一首 → 又开了一次');

      host.select(TrayAction.previous.index);
      await Future<void>.delayed(Duration.zero);
      expect(backend.opened.length, 3);

      host.select(TrayAction.quit.index);
      await Future<void>.delayed(Duration.zero);
      expect(quitCalled, isTrue);
    });

    test('未知 id（越界/负数）忽略，不炸', () async {
      final tray = build();
      await tray.start();
      host.select(99);
      host.select(-1);
      await Future<void>.delayed(Duration.zero);
      expect(quitCalled, isFalse);
    });

    test('图标没挂上时关窗照常退出（没有托盘可回来）', () async {
      host.trayResult = false;
      final tray = build();
      await tray.start();
      expect(await tray.hideToTray(config), isFalse);
      expect(host.count('hideWindow'), 0);
    });

    test('关窗缩到托盘：藏窗口 + 首次气泡 + 记账', () async {
      final tray = build();
      await tray.start();
      expect(await tray.hideToTray(config), isTrue);
      expect(host.count('hideWindow'), 1);
      expect(host.count('notify'), 1);
      expect(config.trayHintShown, isTrue);

      // 第二次不再弹。
      expect(await tray.hideToTray(config), isTrue);
      expect(host.count('notify'), 1);
    });

    test('关掉 closeToTray 就不接关窗', () async {
      final tray = build();
      await tray.start();
      config.closeToTray = false;
      expect(await tray.hideToTray(config), isFalse);
      expect(host.count('hideWindow'), 0);
    });

    test('dispose 删图标并断开菜单订阅', () async {
      final tray = build();
      await tray.start();
      await tray.dispose();
      expect(host.count('removeTray'), 1);
      host.select(TrayAction.quit.index);
      await Future<void>.delayed(Duration.zero);
      expect(quitCalled, isFalse);
    });

    test('平台没有托盘时一切空操作', () async {
      final unsupported = FakeDesktopHost(supported: false);
      addTearDown(unsupported.close);
      final tray =
          TrayController(host: unsupported, player: player, onQuit: () async {});
      await tray.start();
      expect(unsupported.calls, isEmpty);
      expect(await tray.hideToTray(config), isFalse);
      expect(tray.iconShown, isFalse);
    });
  });
}
