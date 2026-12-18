// §7.1 播放栏的 widget 用例：FakePlayer（假后端 PlayerService，见
// fake_player.dart 的立场注）驱动，不需要真 DLL——状态机本身在
// player_service_test 里已全测，这里测的是「栏把状态画对、把操作接对」。
//
// 假后端的事件是纯 Dart 流（微任务投递），tester.pump 就能收到——
// §15.7 陷阱 3 只发生在 NativeCallable 的原生端口事件上，这里没有。
import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart' show LogicalKeyboardKey;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'package:yinxia/config/app_config.dart';
import 'package:yinxia/config/providers.dart';
import 'package:yinxia/core/models/library.dart';
import 'package:yinxia/core/models/track.dart';
import 'package:yinxia/features/downloads/library_track_download.dart';
import 'package:yinxia/features/downloads/providers.dart';
import 'package:yinxia/features/library/providers.dart';
import 'package:yinxia/features/playlist/data/playlist_repository.dart';
import 'package:yinxia/features/playlist/providers.dart';
import 'package:yinxia/platform/desktop_host.dart';
import 'package:yinxia/playback/playback_queue.dart';
import 'package:yinxia/playback/player_providers.dart';
import 'package:yinxia/playback/player_service.dart';
import 'package:yinxia/ui/common/track_cover.dart';
import 'package:yinxia/ui/playback/player_bar.dart';
import 'package:yinxia/ui/playback/player_page.dart';
import 'package:yinxia/ui/playback/vinyl_deck.dart';

import '../fake_desktop_host.dart';
import '../fake_player.dart';

class _Favorites extends Fake implements PlaylistRepository {
  final ids = <String>{};

  @override
  Future<bool> setFavorite(String trackId, bool value) async {
    if (value) {
      ids.add(trackId);
    } else {
      ids.remove(trackId);
    }
    return value;
  }
}

class _TrackDownload extends Fake implements LibraryTrackDownload {
  String? trackId;

  @override
  Future<File> save(Track track, LibraryRoot root) async {
    trackId = track.id;
    return File('downloads/歌曲.mp3');
  }
}

void main() {
  /// 曲目都在库里（id → 路径），播放链能真正走通。
  FakePlayer playablePlayer() => FakePlayer(paths: (id) => '/music/$id.mp3');

  Future<void> pumpBar(WidgetTester tester, FakePlayer player,
      {bool reduceMotion = false, List<Override> extra = const []}) async {
    await tester.pumpWidget(ProviderScope(
      overrides: [...player.overrides, ...extra],
      // 800×600 的默认测试画布：窄屏形态（音量条藏起，走系统音量键）。
      child: MaterialApp(
        builder: reduceMotion
            ? (context, child) => MediaQuery(
                  data:
                      MediaQuery.of(context).copyWith(disableAnimations: true),
                  child: child!,
                )
            : null,
        home: const Scaffold(body: PlayerBar()),
      ),
    ));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
  }

  testWidgets('空状态：没在播的曲目，控制都不可点', (tester) async {
    final player = FakePlayer();
    await pumpBar(tester, player);

    expect(find.text('没有在播的曲目'), findsOneWidget);
    // material_ui 的 tooltip 结构让 byTooltip 拿不到 IconButton 本体，从
    // 图标往上找。
    Finder buttonOf(IconData icon) =>
        find.ancestor(of: find.byIcon(icon), matching: find.byType(IconButton));
    for (final icon in [
      Icons.skip_previous,
      Icons.play_arrow,
      Icons.skip_next,
      Icons.queue_music,
    ]) {
      final button = tester.widget<IconButton>(buttonOf(icon));
      expect(button.onPressed, isNull, reason: '$icon 该禁用');
    }
  });

  testWidgets('播放中：图标切暂停，toggle 和下一首接得上', (tester) async {
    final player = playablePlayer();
    await pumpBar(tester, player);
    await player.service.playQueue(['a', 'b']);
    await tester.pump();

    expect(find.byIcon(Icons.pause), findsOneWidget);
    expect(find.byIcon(Icons.play_arrow), findsNothing);

    await tester.tap(find.byTooltip('暂停'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    expect(player.service.status, PlayerStatus.paused);
    expect(find.byIcon(Icons.play_arrow), findsOneWidget);

    await tester.tap(find.byTooltip('播放'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    expect(player.service.status, PlayerStatus.playing);

    await tester.tap(find.byTooltip('下一首'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    expect(player.service.currentId, 'b');
    expect(player.backend.opened, ['/music/a.mp3', '/music/b.mp3']);
  });

  testWidgets('模式按钮循环：顺序 → 列表循环 → 单曲 → 随机 → 顺序', (tester) async {
    final player = FakePlayer();
    await pumpBar(tester, player);

    expect(player.service.mode, PlayMode.sequential);
    await tester.tap(find.byTooltip('顺序播放'));
    await tester.pump();
    expect(player.service.mode, PlayMode.repeatAll);
    await tester.tap(find.byTooltip('列表循环'));
    await tester.pump();
    expect(player.service.mode, PlayMode.repeatOne);
    await tester.tap(find.byTooltip('单曲循环'));
    await tester.pump();
    expect(player.service.mode, PlayMode.shuffle);
    await tester.tap(find.byTooltip('随机播放'));
    await tester.pump();
    expect(player.service.mode, PlayMode.sequential);
  });

  testWidgets('进度和时长按 mm:ss 上屏', (tester) async {
    final player = playablePlayer();
    await pumpBar(tester, player);
    await player.service.playQueue(['a']);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));

    // 时长来自 open 的回报（FakeAudioBackend 默认 200000 = 03:20）。
    player.backend.tick(65000); // 01:05
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));

    expect(find.text('01:05'), findsOneWidget);
    expect(find.text('03:20'), findsOneWidget);
  });

  testWidgets('队列面板：列出队列，点行跳那首', (tester) async {
    final player = playablePlayer();
    await pumpBar(tester, player);
    await player.service.playQueue(['a', 'b', 'c']);
    await tester.pump();

    await tester.tap(find.byTooltip('播放队列'));
    await tester.pumpAndSettle();

    // 'a' 两处：播放栏标题（Track 查不到回退到 id）+ 队列行。
    expect(find.text('a'), findsNWidgets(2));
    expect(find.text('b'), findsOneWidget);
    expect(find.text('c'), findsOneWidget);

    await tester.tap(find.text('c'));
    await tester.pumpAndSettle();
    // 跳到 c：同一份 ids 重新 playQueue、startIndex=2。
    expect(player.service.currentId, 'c');
  });

  testWidgets('点封面时唱盘页从底部升起，Esc 收起时向下滑', (tester) async {
    final player = playablePlayer();
    await pumpBar(tester, player);
    await player.service.playQueue(['a']);
    await tester.pump();

    // 封面占位图标（Track 查不到 → coverId null → 音符占位）。
    await tester.tap(find.byIcon(Icons.music_note).first);
    await tester.pump();
    final title = find.text('正在播放');
    await tester.pump(const Duration(milliseconds: 24));
    final start = tester.getCenter(title);
    await tester.pump(const Duration(milliseconds: 100));
    final opening = tester.getCenter(title);
    await tester.pump(const Duration(milliseconds: 200));
    final shown = tester.getCenter(title);
    expect(opening.dx, shown.dx);
    expect(opening.dy, allOf(lessThan(start.dy), greaterThan(shown.dy)));

    expect(find.byType(PlayerPage), findsOneWidget);
    expect(find.text('正在播放'), findsOneWidget);
    // 曲目资料查不到时，唱盘页标题回退到 id。
    expect(
      find.descendant(of: find.byType(PlayerPage), matching: find.text('a')),
      findsOneWidget,
    );
    // 歌词区：测试里没有核心，lyrics.get 失败按「暂无歌词」显示。
    expect(find.text('暂无歌词'), findsOneWidget);

    // Esc（§7.5 关弹层）返回后回到播放栏。路由退场动画要泵完路由才从
    // 树里摘掉。刚 push 完页面里没人点过任何东西，焦点在路由自己的
    // FocusScope 上——正好验证 Esc 不依赖先点进 body（焦点不进来
    // 事件到不了页面里的 CallbackShortcuts，那就等于没有）。
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 110));
    final closing = tester.getCenter(title);
    expect(closing.dx, shown.dx);
    expect(closing.dy, allOf(greaterThan(shown.dy), lessThan(start.dy)));
    await tester.pumpAndSettle(
      const Duration(milliseconds: 100),
      EnginePhase.sendSemanticsUpdate,
      const Duration(seconds: 1),
    );
    expect(find.byType(PlayerPage), findsNothing);
    // 播放栏还在（MiniPlayer 常驻），标题回退 id 的 'a' 又可见。
    expect(find.text('a'), findsOneWidget);
  });

  testWidgets('开启减少动态效果时唱盘页直接显示和关闭', (tester) async {
    final player = playablePlayer();
    await pumpBar(tester, player, reduceMotion: true);
    await player.service.playQueue(['a']);
    await tester.pump();

    await tester.tap(find.byIcon(Icons.music_note).first);
    await tester.pump();
    expect(tester.getCenter(find.text('正在播放')).dy, lessThan(56));

    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pump();
    expect(find.byType(PlayerPage), findsNothing);
  });

  testWidgets('唱盘页可以喜欢、取消喜欢并下载当前远程曲目', (tester) async {
    final player = playablePlayer();
    final favorites = _Favorites();
    final download = _TrackDownload();
    final track = Track.fromJson({'id': 'a', 'rootId': 'drive', 'title': '歌曲'});
    const root = LibraryRoot(
        id: 'drive',
        path: '',
        enabled: true,
        addedAt: 0,
        trackCount: 1,
        kind: 'gdrive');
    await tester.pumpWidget(ProviderScope(
      overrides: [
        ...player.overrides,
        nowPlayingProvider.overrideWith((ref) async => track),
        libraryRootsProvider.overrideWith((ref) async => [root]),
        favoriteIdsProvider.overrideWith((ref) async => {...favorites.ids}),
        playlistRepositoryProvider.overrideWithValue(favorites),
        libraryTrackDownloadProvider.overrideWithValue(download),
      ],
      child: const MaterialApp(home: PlayerPage()),
    ));
    await player.service.playQueue(['a']);
    await player.service.toggle();
    await tester.pumpAndSettle();

    double buttonY(String label) => tester.getCenter(find.byTooltip(label)).dy;
    void expectActionsBesideQueue() {
      final queueY = buttonY('播放队列');
      expect(buttonY('收藏'), closeTo(queueY, 1));
      expect(buttonY('下载'), closeTo(queueY, 1));
    }

    expectActionsBesideQueue();
    expect(buttonY('播放'), closeTo(buttonY('播放队列'), 1));

    await tester.tap(find.byTooltip('收藏'));
    await tester.pumpAndSettle();
    expect(favorites.ids, {'a'});
    await tester.tap(find.byTooltip('取消收藏'));
    await tester.pumpAndSettle();
    expect(favorites.ids, isEmpty);

    await tester.tap(find.byTooltip('下载'));
    await tester.pumpAndSettle();
    expect(download.trackId, 'a');
    expect(find.textContaining('已下载：'), findsOneWidget);

    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(360, 760);
    addTearDown(tester.view.reset);
    await tester.pumpAndSettle();
    // 手机沉浸式布局：5 键主播控栏（含播放队列）严格水平居中，
    // 收藏在曲名行右侧，下载在底排工具栏，唱片和播放键中心都对齐屏幕中轴（180px）。
    expect(buttonY('播放队列'), closeTo(buttonY('播放'), 1));
    expect(buttonY('收藏'), lessThan(buttonY('播放')));
    expect(buttonY('下载'), greaterThan(buttonY('播放')));
    expect(tester.getCenter(find.byTooltip('播放')).dx, closeTo(180, 2));
    expect(tester.getCenter(find.byType(VinylDisc)).dx, closeTo(180, 2));
  });

  testWidgets('播放页点击下一首时，曲目加载过渡期间不闪现原始 UUID', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(360, 760);
    addTearDown(tester.view.reset);

    final player = playablePlayer();
    final t1 = Track.fromJson({
      'id': 'uuid-track-1',
      'rootId': 'r',
      'title': '骑士精神',
      'artist': '蔡依林',
      'album': '看我72变',
    });
    final t2 = Track.fromJson({
      'id': 'uuid-track-2',
      'rootId': 'r',
      'title': '布拉格广场',
      'artist': '蔡依林',
      'album': '看我72变',
    });
    final secondTrackGate = Completer<Track?>();

    await tester.pumpWidget(ProviderScope(
      overrides: [
        ...player.overrides,
        nowPlayingProvider.overrideWith((ref) async {
          final id = ref.watch(
            playerServiceProvider.select((s) => s.currentId),
          );
          if (id == 'uuid-track-1') return t1;
          if (id == 'uuid-track-2') return secondTrackGate.future;
          return null;
        }),
      ],
      child: const MaterialApp(home: PlayerPage()),
    ));
    await player.service.playQueue(['uuid-track-1', 'uuid-track-2']);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 250));
    expect(find.text('骑士精神'), findsOneWidget);

    // 点下一首：currentId 已切到 uuid-track-2，但异步查库尚未返回。
    await tester.tap(find.byTooltip('下一首'));
    await tester.pump();
    expect(player.service.currentId, 'uuid-track-2');
    expect(find.text('uuid-track-2'), findsNothing, reason: '不得闪现原始曲目 ID');
    expect(find.text('骑士精神'), findsOneWidget, reason: '过渡帧保持上一首标题防跳动');

    // 新曲目元数据返回后平滑切换为新歌名。
    secondTrackGate.complete(t2);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 250));
    expect(find.text('布拉格广场'), findsOneWidget);
    expect(find.text('uuid-track-2'), findsNothing);
  });

  testWidgets('倍速：播放页标题栏选 1.5×，播放器和 config 都跟上（FR-5.3）', (tester) async {
    final player = playablePlayer();
    final config = AppConfig.forTesting();
    await tester.pumpWidget(ProviderScope(
      overrides: player.overridesWith(config),
      child: const MaterialApp(home: PlayerPage()),
    ));
    await tester.pump();
    await player.service.playQueue(['a']);
    await tester.pump();

    expect(find.text('1.0×'), findsOneWidget);
    await tester.tap(find.text('1.0×'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('1.5×').last);
    await tester.pumpAndSettle();

    expect(player.service.rate, 1.5);
    expect(player.backend.lastRate, 1.5);
    expect(config.playbackRate, 1.5);
    expect(find.text('1.5×'), findsOneWidget);
  });

  group('手机竖屏（<600）的两行式 MiniPlayer', () {
    void phone(WidgetTester tester) {
      // 默认 devicePixelRatio 3：1200×2400 物理 = 400×800 逻辑。
      tester.view.physicalSize = const Size(1200, 2400);
      addTearDown(tester.view.reset);
    }

    testWidgets('标题看得见；只留 ▶ ⏭ 队列，进度是细条不是滑块', (tester) async {
      phone(tester);
      final player = playablePlayer();
      await pumpBar(tester, player);
      await player.service.playQueue(['a', 'b']);
      await tester.pump();
      player.backend.tick(50000);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));

      expect(find.text('a'), findsOneWidget);
      expect(find.byIcon(Icons.pause), findsOneWidget);
      expect(find.byIcon(Icons.skip_next), findsOneWidget);
      expect(find.byIcon(Icons.queue_music), findsOneWidget);
      expect(find.byIcon(Icons.skip_previous), findsNothing);
      expect(find.byType(Slider), findsNothing);
      final bar = tester.widget<LinearProgressIndicator>(
          find.byType(LinearProgressIndicator));
      expect(bar.value, closeTo(50000 / 200000, 1e-9));

      // 左边是一张唱片（不是方的封面）；曲目资料查不到（没有这一首）时中间
      // 是音符占位，不转。
      expect(find.byType(VinylDisc), findsOneWidget);
      expect(
        find.descendant(
            of: find.byType(VinylDisc),
            matching: find.byIcon(Icons.music_note)),
        findsOneWidget,
      );

      await tester.tap(find.byTooltip('下一首'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      expect(player.service.currentId, 'b');
    });

    // 迷你栏里那张唱片转到了多少圈。
    double discTurns(WidgetTester tester) => tester
        .widget<RotationTransition>(find.descendant(
            of: find.byType(VinylDisc),
            matching: find.byType(RotationTransition)))
        .turns
        .value;

    /// 有一首在播、曲目资料查得到的迷你栏。封面路径不查核心（这个文件里
    /// 没有核心）：查不到，中间画音符占位。
    Future<void> pumpPlayingBar(WidgetTester tester, FakePlayer player,
        {bool reduceMotion = false}) async {
      final track =
          Track.fromJson({'id': 'a', 'rootId': 'drive', 'title': '歌曲'});
      await pumpBar(tester, player, reduceMotion: reduceMotion, extra: [
        nowPlayingProvider.overrideWith((ref) async => track),
        trackCoverPathProvider.overrideWith((ref, id) async => null),
      ]);
      await player.service.playQueue(['a']);
      // 唱片转起来以后每帧都在排新帧，pumpAndSettle 等不到「静止」：唱片在
      // 转的这几步只用固定步长的 pump。
      await tester.pump();
    }

    testWidgets('唱片：播放时转，暂停停在当时的角度，继续播放接着转', (tester) async {
      phone(tester);
      final player = playablePlayer();
      await pumpPlayingBar(tester, player);

      await tester.pump(const Duration(seconds: 1));
      expect(discTurns(tester), greaterThan(0));
      final pausedAt = discTurns(tester);

      await player.service.toggle(); // 暂停
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));
      expect(find.byIcon(Icons.play_arrow), findsOneWidget);
      expect(discTurns(tester), pausedAt);

      await player.service.toggle(); // 继续
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));
      expect(discTurns(tester), greaterThan(pausedAt));
    });

    testWidgets('系统「减少动态效果」开着：唱片不转', (tester) async {
      phone(tester);
      final player = playablePlayer();
      await pumpPlayingBar(tester, player, reduceMotion: true);

      await tester.pump(const Duration(seconds: 2));
      expect(find.byIcon(Icons.pause), findsOneWidget);
      expect(discTurns(tester), 0);
    });

    testWidgets('点栏进全屏播放页；空闲时点了不动', (tester) async {
      phone(tester);
      final player = playablePlayer();
      await pumpBar(tester, player);
      await tester.tap(find.text('没有在播的曲目'));
      await tester.pump();
      expect(find.byType(PlayerPage), findsNothing);

      await player.service.playQueue(['a']);
      await tester.pump();
      await tester.tap(find.text('a'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      expect(find.byType(PlayerPage), findsOneWidget);
    });
  });

  group('「词」按钮', () {
    /// 宽屏形态才有「词」（800 宽的默认画布是窄屏栏）。
    Future<void> pumpWide(WidgetTester tester, FakeDesktopHost host) async {
      tester.view.physicalSize = const Size(1400, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final player = FakePlayer(paths: (id) => '/music/$id.mp3');
      await tester.pumpWidget(ProviderScope(
        overrides: [
          ...player.overrides,
          desktopHostProvider.overrideWithValue(host),
        ],
        child: const MaterialApp(home: Scaffold(body: PlayerBar())),
      ));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      await player.service.playQueue(['a']);
      await tester.pump();
    }

    testWidgets('有原生端的桌面：开关桌面悬浮歌词，不跳到播放页', (tester) async {
      final host = FakeDesktopHost();
      addTearDown(host.close);
      await pumpWide(tester, host);
      expect(find.byTooltip('桌面歌词'), findsOneWidget);

      await tester.tap(find.byTooltip('桌面歌词'));
      await tester.pump();
      expect(host.count('floatingLyricsShow'), 1);
      expect(find.byTooltip('关闭桌面歌词'), findsOneWidget);
      expect(find.byType(PlayerPage), findsNothing);

      await tester.tap(find.byTooltip('关闭桌面歌词'));
      await tester.pump();
      expect(host.count('floatingLyricsHide'), 1);
      expect(find.byTooltip('桌面歌词'), findsOneWidget);
    });

    testWidgets('没有原生端（手机）：还是进全屏播放页看歌词', (tester) async {
      final host = FakeDesktopHost(supported: false);
      addTearDown(host.close);
      await pumpWide(tester, host);

      await tester.tap(find.byTooltip('歌词'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      expect(find.byType(PlayerPage), findsOneWidget);
      expect(host.calls, isEmpty);
    });
  });

  group('分档', () {
    testWidgets('窗口 900–1100 宽：播放栏用一行式，右段不溢出', (tester) async {
      // 壳里播放栏比窗口窄 201（左侧导航 + 分隔线），这里照这个关系摆。
      for (final window in const [900.0, 1000.0, 1099.0]) {
        tester.view.physicalSize = Size(window, 700);
        tester.view.devicePixelRatio = 1;
        final player = FakePlayer(paths: (id) => '/music/$id.mp3');
        await tester.pumpWidget(ProviderScope(
          key: UniqueKey(),
          overrides: player.overrides,
          child: MaterialApp(
            home: Scaffold(
              body: Align(
                alignment: Alignment.bottomCenter,
                child: SizedBox(
                  width: window - 201,
                  child: const PlayerBar(),
                ),
              ),
            ),
          ),
        ));
        await player.service.playQueue(['a']);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 100));
        // 布局溢出在用例里会直接报成异常。
        expect(tester.takeException(), isNull, reason: '窗口 $window 宽');
      }
      tester.view.resetPhysicalSize();
      tester.view.resetDevicePixelRatio();
    });

    testWidgets('窗口 1280：三段式摆得开（1100 刚够，测试字体偏宽，用宽一点的窗口验）', (tester) async {
      tester.view.physicalSize = const Size(1280, 700);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final player = FakePlayer(paths: (id) => '/music/$id.mp3');
      await tester.pumpWidget(ProviderScope(
        overrides: player.overrides,
        child: const MaterialApp(
          home: Scaffold(
            body: Align(
              alignment: Alignment.bottomCenter,
              child: SizedBox(width: 1079, child: PlayerBar()),
            ),
          ),
        ),
      ));
      await tester.pump();
      // 三段式才有「词」（一行式和窄屏栏没有）。
      expect(find.text('词'), findsWidgets);
      expect(tester.takeException(), isNull);

      // 中段 5 个播控按钮之间留足呼吸感间距，不再彼此紧贴。
      final modeCenter = tester.getCenter(find.byTooltip('顺序播放')).dx;
      final prevCenter = tester.getCenter(find.byTooltip('上一首')).dx;
      final playCenter = tester.getCenter(find.byTooltip('播放')).dx;
      final nextCenter = tester.getCenter(find.byTooltip('下一首')).dx;
      final lyricsCenter = tester.getCenter(find.text('词')).dx;
      expect(prevCenter - modeCenter, greaterThanOrEqualTo(52));
      expect(playCenter - prevCenter, greaterThanOrEqualTo(52));
      expect(nextCenter - playCenter, greaterThanOrEqualTo(52));
      expect(lyricsCenter - nextCenter, greaterThanOrEqualTo(52));
    });

    testWidgets('音量控制：点喇叭静音后恢复原音量，低音量切换为 volume_down 图标', (tester) async {
      tester.view.physicalSize = const Size(1280, 700);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final player = FakePlayer(paths: (id) => '/music/$id.mp3');
      await player.service.setVolume(0.75);
      await tester.pumpWidget(ProviderScope(
        overrides: [
          ...player.overrides,
          appConfigProvider.overrideWithValue(AppConfig.forTesting()),
        ],
        child: const MaterialApp(
          home: Scaffold(
            body: Align(
              alignment: Alignment.bottomCenter,
              child: SizedBox(width: 1079, child: PlayerBar()),
            ),
          ),
        ),
      ));
      await tester.pump();

      expect(find.byIcon(Icons.volume_up), findsOneWidget);
      await tester.tap(find.byIcon(Icons.volume_up));
      await tester.pump();
      expect(player.service.volume, 0.0);
      expect(find.byIcon(Icons.volume_off), findsOneWidget);

      // 再次点击取消静音：恢复到之前的 0.75 而不是写死回 0.5。
      await tester.tap(find.byIcon(Icons.volume_off));
      await tester.pump();
      expect(player.service.volume, closeTo(0.75, 1e-9));

      // 低于 50% 切换为低音量喇叭图标。
      await player.service.setVolume(0.3);
      await tester.pump();
      expect(find.byIcon(Icons.volume_down), findsOneWidget);
    });
  });
}
