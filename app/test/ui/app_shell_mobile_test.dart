// §7.1 移动端导航（<900px）的 widget 用例：底部 4 Tab（发现/音乐库/
// 播放列表/我的）、音乐库 chips 切子分区、「我的」push 二级页、MiniPlayer
// 常驻。
//
// 后半组是手机竖屏（360 / 320 逻辑宽）走真实导航的曲目页回归：共用曲目行
// 在这个宽度换紧凑布局（track_table.dart 文件头），歌单 / 我喜欢的 /
// 最近播放 / 专辑详情的标题、来源、移除、拖拽手柄都要在，不能溢出。
//
// 和 songs_page_test 同一立场（§10.2 的「不做 fake」对 UI 层同样成立）：
// 对真的 libyinxia_core.dll 跑——默认 Tab 就要建 SongsPage，绕不开核心。
// 没构建过核心的机器上整组跳过。FakeAsync 收尾坑同 songs_page_test 的
// 文件头注（teardown 不泵微任务 → fixture 不挂 addTearDown，body 里收）。
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'package:yinxia/features/library/data/library_repository.dart';
import 'package:yinxia/features/library/providers.dart';
import 'package:yinxia/features/playback/data/playback_repository.dart';
import 'package:yinxia/features/playlist/data/playlist_repository.dart';
import 'package:yinxia/ui/app_shell.dart';
import 'package:yinxia/ui/common/track_table.dart';
import 'package:yinxia/ui/discover/discover_page.dart';
import 'package:yinxia/ui/library/album_detail_page.dart';
import 'package:yinxia/ui/library/albums_page.dart';
import 'package:yinxia/ui/library/artists_page.dart';
import 'package:yinxia/ui/library/songs_page.dart';
import 'package:yinxia/ui/playback/player_bar.dart';
import 'package:yinxia/ui/playlist/favorites_page.dart';
import 'package:yinxia/ui/playlist/playlist_detail_page.dart';
import 'package:yinxia/ui/playlist/playlists_page.dart';
import 'package:yinxia/ui/playlist/recent_page.dart';
import 'package:yinxia/ui/settings/settings_page.dart';

import '../core_test_util.dart';
import '../fake_player.dart';

void main() {
  group('AppShell 移动端导航',
      skip: coreLibraryAvailable ? null : kNoCoreLibraryReason, () {
    Future<void> settle(WidgetTester tester) => tester.pumpAndSettle(
          // 不用无参 pumpAndSettle：默认超时 10 分钟。200ms 步进、1 秒墙钟
          // 上限，足够所有微任务级联跑完。
          const Duration(milliseconds: 200),
          EnginePhase.sendSemanticsUpdate,
          const Duration(seconds: 1),
        );

    // [phoneWidth] 给了就是手机竖屏（宽 × 740 逻辑，dpr 1）；不给是默认的
    // 800×600，仍在窄屏分支（§7.1 的 <900px）里。
    Future<void> pumpShell(WidgetTester tester, CoreFixture f,
        {double? phoneWidth}) async {
      if (phoneWidth != null) {
        tester.view.devicePixelRatio = 1;
        tester.view.physicalSize = Size(phoneWidth, 740);
        addTearDown(tester.view.reset);
      }
      await tester.pumpWidget(ProviderScope(
        overrides: [
          coreClientProvider.overrideWithValue(f.core),
          ...fakePlayerOverrides(),
        ],
        child: const MaterialApp(home: AppShell()),
      ));
      await settle(tester);
    }

    /// 扫好 [tracks] 首（文件名 01、02……，标签为空）的库。
    Future<CoreFixture> scannedFixture(WidgetTester tester,
        {int tracks = 2}) async {
      final f = await CoreFixture.open(registerTeardown: false);
      for (var i = 1; i <= tracks; i++) {
        writeWav(f.sub('music/One/${i.toString().padLeft(2, '0')}.wav'));
      }
      final repo = LibraryRepository(f.core);
      await repo.addRoot(f.sub('music'));
      await repo.startScan();
      // FakeAsync 里 fake timer 不走真实时间，不能用 waitForScan；
      // pump 兼任送帧 + 让真实时间流逝给扫描线程。
      for (var i = 0; i < 400; i++) {
        final status = await f.core.call('library.scan.status');
        if (status['running'] != true) break;
        await tester.pump(const Duration(milliseconds: 50));
      }
      return f;
    }

    testWidgets('窄屏四 Tab，默认落音乐库（歌曲），MiniPlayer 常驻', (tester) async {
      final f = await CoreFixture.open(registerTeardown: false);
      await pumpShell(tester, f);

      // 底部 Tab 四个。
      expect(find.text('发现'), findsOneWidget);
      // 「音乐库」两处：顶栏标题 + Tab 标签。
      expect(find.text('音乐库'), findsNWidgets(2));
      expect(find.text('播放列表'), findsOneWidget);
      expect(find.text('我的'), findsOneWidget);

      // 默认 Tab 是音乐库，子分区默认歌曲。
      expect(find.byType(SongsPage), findsOneWidget);
      expect(find.byType(AlbumsPage), findsNothing);

      // 播放栏（MiniPlayer）压在底部 Tab 上面（§7.1 常驻）。
      expect(find.byType(PlayerBar), findsOneWidget);

      await f.finishInBody();
    });

    testWidgets('音乐库 chips 切专辑/艺术家', (tester) async {
      final f = await CoreFixture.open(registerTeardown: false);
      await pumpShell(tester, f);

      await tester.tap(find.text('专辑'));
      await tester.pumpAndSettle(
        const Duration(milliseconds: 200),
        EnginePhase.sendSemanticsUpdate,
        const Duration(seconds: 1),
      );
      expect(find.byType(AlbumsPage), findsOneWidget);
      expect(find.byType(SongsPage), findsNothing);

      await tester.tap(find.text('艺术家'));
      await tester.pumpAndSettle(
        const Duration(milliseconds: 200),
        EnginePhase.sendSemanticsUpdate,
        const Duration(seconds: 1),
      );
      expect(find.byType(ArtistsPage), findsOneWidget);

      await f.finishInBody();
    });

    testWidgets('发现/播放列表 Tab 进对应分区', (tester) async {
      final f = await CoreFixture.open(registerTeardown: false);
      await pumpShell(tester, f);

      await tester.tap(find.text('发现'));
      await tester.pumpAndSettle(
        const Duration(milliseconds: 200),
        EnginePhase.sendSemanticsUpdate,
        const Duration(seconds: 1),
      );
      expect(find.byType(DiscoverPage), findsOneWidget);

      await tester.tap(find.text('播放列表'));
      await tester.pumpAndSettle(
        const Duration(milliseconds: 200),
        EnginePhase.sendSemanticsUpdate,
        const Duration(seconds: 1),
      );
      expect(find.byType(PlaylistsPage), findsOneWidget);

      await f.finishInBody();
    });

    testWidgets('「我的」四项 push 二级页，返回回到落地列表', (tester) async {
      final f = await CoreFixture.open(registerTeardown: false);
      await pumpShell(tester, f);

      await tester.tap(find.text('我的'));
      await tester.pumpAndSettle(
        const Duration(milliseconds: 200),
        EnginePhase.sendSemanticsUpdate,
        const Duration(seconds: 1),
      );

      for (final entry in ['我喜欢的', '最近播放', '下载', '设置']) {
        expect(find.text(entry), findsOneWidget);
      }

      // push 的二级页带 AppBar（内容页自己没有 Scaffold）。
      await tester.tap(find.text('设置'));
      await tester.pumpAndSettle(
        const Duration(milliseconds: 200),
        EnginePhase.sendSemanticsUpdate,
        const Duration(seconds: 1),
      );
      expect(find.byType(SettingsPage), findsOneWidget);
      expect(find.byType(BackButton), findsOneWidget);

      await tester.pageBack();
      await tester.pumpAndSettle(
        const Duration(milliseconds: 200),
        EnginePhase.sendSemanticsUpdate,
        const Duration(seconds: 1),
      );
      expect(find.byType(SettingsPage), findsNothing);
      // 回到「我的」落地列表，而不是切去别的 Tab。
      expect(find.text('我喜欢的'), findsOneWidget);

      await f.finishInBody();
    });

    testWidgets('360 宽：歌单详情是紧凑行，来源在小字里，移除和拖拽手柄都在', (tester) async {
      final f = await scannedFixture(tester, tracks: 3);
      final items = (await LibraryRepository(f.core).queryTracks()).items;
      final playlists = PlaylistRepository(f.core);
      final id = await playlists.create('夜跑');
      await playlists.addItems(id, [for (final t in items) t.id]);
      await pumpShell(tester, f, phoneWidth: 360);

      // 「播放列表」Tab → 「夜跑」→ 详情。手机上是 push 的二级路由，带返回键。
      await tester.tap(find.text('播放列表'));
      await settle(tester);
      await tester.tap(find.text('夜跑'));
      await settle(tester);
      expect(find.byType(PlaylistDetailPage), findsOneWidget);
      expect(find.byType(BackButton), findsOneWidget);

      // 三行都是紧凑行：标题在，来源并进了标题下的小字；桌面表头不画。
      expect(find.byType(TrackRow), findsNWidgets(3));
      expect(tester.getSize(find.byType(TrackTableHeader)), Size.zero);
      expect(find.text('标题'), findsNothing);
      expect(find.textContaining('本机'), findsNWidgets(3));
      for (final t in items) {
        expect(find.text(t.title), findsOneWidget);
      }
      // 行尾的拖拽手柄和「从歌单移除」都在屏幕内。
      expect(find.byIcon(Icons.drag_handle), findsNWidgets(3));
      expect(find.byTooltip('从歌单移除'), findsNWidgets(3));
      expect(tester.getRect(find.byTooltip('从歌单移除').last).right,
          lessThanOrEqualTo(360));
      expect(tester.takeException(), isNull);

      // 行尾 ✕ 移除第一条：剩两行（removeItems + invalidate 链路）。
      final removed = (await playlists.items(id)).first.trackId;
      await tester.tap(find.byTooltip('从歌单移除').first);
      await settle(tester);
      expect(find.byType(TrackRow), findsNWidgets(2));
      expect(
        (await playlists.items(id)).map((item) => item.trackId),
        isNot(contains(removed)),
      );

      // 拖拽排序：按住第一行的手柄往下拖过一整行再松手，核心里的条目
      // 顺序跟着变（moveItem 的 before/after 语义在 repositories_test 验）。
      final before = (await playlists.items(id)).map((i) => i.trackId).toList();
      final gesture = await tester
          .startGesture(tester.getCenter(find.byIcon(Icons.drag_handle).first));
      for (var step = 0; step < 4; step++) {
        await gesture.moveBy(const Offset(0, 30));
        await tester.pump(const Duration(milliseconds: 100));
      }
      await gesture.up();
      await settle(tester);
      final after = (await playlists.items(id)).map((i) => i.trackId).toList();
      expect(after, isNot(equals(before)));
      expect(after.toSet(), before.toSet());
      expect(find.byType(TrackRow), findsNWidgets(2));
      expect(tester.takeException(), isNull);

      await f.finishInBody();
    });

    testWidgets('360 宽：「我的」进我喜欢的 / 最近播放，紧凑行不溢出', (tester) async {
      final f = await scannedFixture(tester);
      final items = (await LibraryRepository(f.core).queryTracks()).items;
      final playlists = PlaylistRepository(f.core);
      for (final t in items) {
        await playlists.setFavorite(t.id, true);
      }
      final playback = PlaybackRepository(f.core);
      await playback.recordPlay(items[0].id, playedAt: 1000);
      await playback.recordPlay(items[1].id, playedAt: 2000);
      await pumpShell(tester, f, phoneWidth: 360);

      await tester.tap(find.text('我的'));
      await settle(tester);

      // 我喜欢的：两行紧凑行，红心和 ⋯ 都在行尾。
      await tester.tap(find.text('我喜欢的'));
      await settle(tester);
      expect(find.byType(FavoritesPage), findsOneWidget);
      expect(find.byType(TrackRow), findsNWidgets(2));
      expect(find.text('标题'), findsNothing);
      expect(find.textContaining('本机'), findsNWidgets(2));
      expect(find.byTooltip('取消收藏'), findsNWidgets(2));
      expect(find.byIcon(Icons.more_vert), findsNWidgets(2));
      expect(tester.takeException(), isNull);
      await tester.pageBack();
      await settle(tester);

      // 最近播放：头部「播放全部」+ 时间并进小字。
      await tester.tap(find.text('最近播放'));
      await settle(tester);
      expect(find.byType(RecentPage), findsOneWidget);
      expect(find.byType(TrackRow), findsNWidgets(2));
      expect(find.text('标题'), findsNothing);
      expect(find.text('播放全部'), findsOneWidget);
      expect(find.text('清空最近播放'), findsOneWidget);
      expect(tester.getRect(find.text('清空最近播放')).right, lessThanOrEqualTo(360));
      expect(tester.takeException(), isNull);

      await f.finishInBody();
    });

    testWidgets('320 宽：最近播放头部的两个操作换行，不溢出', (tester) async {
      final f = await scannedFixture(tester);
      final items = (await LibraryRepository(f.core).queryTracks()).items;
      await PlaybackRepository(f.core).recordPlay(items[0].id, playedAt: 1000);
      await pumpShell(tester, f, phoneWidth: 320);

      await tester.tap(find.text('我的'));
      await settle(tester);
      await tester.tap(find.text('最近播放'));
      await settle(tester);

      expect(find.byType(TrackRow), findsOneWidget);
      expect(find.text('播放全部'), findsOneWidget);
      expect(find.text('清空最近播放'), findsOneWidget);
      expect(tester.getRect(find.text('清空最近播放')).right, lessThanOrEqualTo(320));
      expect(tester.getRect(find.byType(TrackRow).first).left,
          greaterThanOrEqualTo(0));
      expect(tester.takeException(), isNull);

      await f.finishInBody();
    });

    testWidgets('360 宽：专辑详情是紧凑行，不溢出', (tester) async {
      final f = await scannedFixture(tester);
      await pumpShell(tester, f, phoneWidth: 360);

      // 音乐库 → 「专辑」chip → 卡片 → 详情（push 的二级路由）。
      await tester.tap(find.text('专辑'));
      await settle(tester);
      expect(find.text('未知专辑'), findsOneWidget);
      await tester.tap(find.text('未知专辑'));
      await settle(tester);
      expect(find.byType(AlbumDetailPage), findsOneWidget);
      expect(find.byType(TrackRow), findsNWidgets(2));
      expect(find.text('标题'), findsNothing);
      expect(find.textContaining('本机'), findsNWidgets(2));
      expect(tester.takeException(), isNull);

      await f.finishInBody();
    });
  });
}
