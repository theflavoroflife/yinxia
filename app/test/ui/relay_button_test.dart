// 播放栏的「接力」按钮和面板（design.md §21.4）：没有可以接力的设备时不占位，
// 有了才出现；点开是设备列表，点一台就接到本机播放器。控制器是真的（对着
// features/relay/relay_fakes.dart 的假数据层），播放器是 FakePlayer。
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'package:yinxia/features/relay/providers.dart';
import 'package:yinxia/features/relay/relay_controller.dart';
import 'package:yinxia/playback/player_service.dart' show PlayerStatus;
import 'package:yinxia/ui/playback/player_bar.dart';
import 'package:yinxia/ui/theme/theme.dart';

import '../fake_player.dart';
import '../features/relay/relay_fakes.dart';

void main() {
  /// 「手机」正在播它库里的「歌」，离上报时刻过了 [ageMs]。
  FakeRelayStore storeWithPeer({
    bool playing = true,
    int positionMs = 30000,
    int ageMs = 1000,
  }) {
    // 「现在」用真实时钟：面板上「几分钟前」那句是拿 DateTime.now() 算的。
    final store = FakeRelayStore()..now = DateTime.now().millisecondsSinceEpoch;
    store.items = [
      relayPeer(
          playing: playing,
          positionMs: positionMs,
          capturedAt: store.now - ageMs)
    ];
    return store;
  }

  /// 按「5 分钟同步一次」算（「正在播放」的时间窗 15 分钟）。
  RelayController controllerFor(FakeRelayStore store, FakePlayer player) =>
      RelayController(
        store: store,
        player: player.service,
        autoSyncMinutes: () => 5,
        sharing: () => true,
        syncSoon: () {},
        now: () => store.now,
      )..attach(null);

  /// 挂上播放栏。[barWidth] 给了就是壳里的摆法（播放栏比窗口窄 201，贴底）。
  /// 同一个用例里反复调要给一样的结构：树原地更新，播放器和控制器才不会被
  /// 丢掉重建（ChangeNotifierProvider 在自己被丢弃时会 dispose 掉它们）。
  Future<void> pumpBar(
    WidgetTester tester,
    FakePlayer player,
    RelayController controller, {
    Size? window,
    double? barWidth,
  }) async {
    if (window != null) {
      tester.view.physicalSize = window;
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
    }
    await tester.pumpWidget(ProviderScope(
      overrides: [
        ...player.overrides,
        relayControllerProvider.overrideWith((ref) => controller),
      ],
      child: MaterialApp(
        home: Scaffold(
          body: barWidth == null
              ? const PlayerBar()
              : Align(
                  alignment: Alignment.bottomCenter,
                  child: SizedBox(width: barWidth, child: const PlayerBar()),
                ),
        ),
      ),
    ));
    await tester.pump();
  }

  testWidgets('没有可以接力的设备时按钮不出现；有的话出现，正在播放的亮成主色', (tester) async {
    final player = FakePlayer(paths: (id) => '/music/$id.mp3');
    final store = storeWithPeer();
    store.items = const [];
    final controller = controllerFor(store, player);
    await pumpBar(tester, player, controller);
    expect(find.byIcon(Icons.devices), findsNothing);

    store.items = [relayPeer(capturedAt: store.now - 30 * 1000)];
    await controller.refresh();
    await tester.pump();
    expect(find.byTooltip('别的设备正在播放，可以接力'), findsOneWidget);
    final colors = YxColors.of(tester.element(find.byIcon(Icons.devices)));
    expect(
        tester.widget<Icon>(find.byIcon(Icons.devices)).color, colors.primary);

    // 对面暂停了：图标退回次要色，提示只说「接力」。
    store.items = [relayPeer(playing: false, capturedAt: store.now - 1000)];
    await controller.refresh();
    await tester.pump();
    expect(find.byTooltip('接力'), findsOneWidget);
    expect(tester.widget<Icon>(find.byIcon(Icons.devices)).color,
        colors.textSecondary);
  });

  testWidgets('点开是设备列表；点一台设备就从它此刻的位置接着播，面板收起', (tester) async {
    final player = FakePlayer(paths: (id) => '/music/$id.mp3');
    final store = storeWithPeer(positionMs: 30000, ageMs: 1000);
    store.resolves['dev-b'] = (trackId: 'a', queueIds: ['a', 'b']);
    final controller = controllerFor(store, player);
    await pumpBar(tester, player, controller);

    await tester.tap(find.byIcon(Icons.devices));
    await tester.pumpAndSettle();
    expect(find.text('接力'), findsOneWidget);
    expect(find.text('手机'), findsOneWidget);
    // 本机库里那首的标签要问核心（用例里没有）：先按对方记录里的写。
    expect(find.text('正在播放 · 歌 - 手'), findsOneWidget);

    await tester.tap(find.text('手机'));
    for (var i = 0; i < 4; i++) {
      await tester.pump(const Duration(milliseconds: 200));
    }
    expect(find.text('接力'), findsNothing, reason: '面板收起');
    expect(player.backend.opened, ['/music/a.mp3']);
    expect(player.backend.seeks, [31000], reason: '上报时 30 秒，之后又过了 1 秒');
    expect(player.service.currentId, 'a');
    expect(player.service.queueIds, ['a', 'b']);
    expect(player.service.status, PlayerStatus.playing);
    expect(store.writes.last.playing, isTrue, reason: '本机开始播了，自己那一行照常跟着写');
  });

  testWidgets('三档播放栏都放得下；宽屏的中段补了一块等宽的空白，播放键不挪位', (tester) async {
    final player = FakePlayer(paths: (id) => '/music/$id.mp3');
    final store = storeWithPeer();
    final controller = controllerFor(store, player);

    // 窗口 1280 → 播放栏 1079 宽：三段式。
    store.items = const [];
    await controller.refresh();
    await pumpBar(tester, player, controller,
        window: const Size(1280, 700), barWidth: 1079);
    final playBefore = tester.getCenter(find.byIcon(Icons.play_arrow)).dx;
    expect(find.byIcon(Icons.devices), findsNothing);

    store.items = [relayPeer(capturedAt: store.now - 1000)];
    await controller.refresh();
    await pumpBar(tester, player, controller,
        window: const Size(1280, 700), barWidth: 1079);
    expect(find.byIcon(Icons.devices), findsOneWidget);
    expect(tester.getCenter(find.byIcon(Icons.play_arrow)).dx, playBefore,
        reason: '中段的播放键要一直居中');
    expect(tester.takeException(), isNull, reason: '三段式不溢出');

    // 窗口 900–1099：一行式；窗口 400：窄屏栏。布局溢出在用例里直接报成异常。
    for (final (window, bar) in const [
      (900.0, 699.0),
      (1099.0, 898.0),
      (400.0, 400.0),
    ]) {
      await pumpBar(tester, player, controller,
          window: Size(window, 700), barWidth: bar);
      expect(find.byIcon(Icons.devices), findsOneWidget,
          reason: '窗口 $window 宽');
      expect(tester.takeException(), isNull, reason: '窗口 $window 宽');
    }
  });
}
