// §7.1 移动端导航（<900px）的 widget 用例：底部 3 Tab（发现/音乐库/我的）、
// 音乐库的页内标签切子分区（2026-12-10 起和桌面同一种标签，§7.3 落地注
// 「窄屏的音乐库」）、「我的」push 二级页、MiniPlayer 常驻。
//
// 「我的」页 2026-12-10 按网易云手机端重排（§7.1 落地注「手机端重排」）：
// 顶上一行图标入口，下面直接列歌单。入口照旧 push 二级页；歌单行、标题行的
// 「+」新建、没有歌单时的提示各有一条用例。同一天用户同意把和它重复的
// 「播放列表」Tab 并掉（§13.1）：底部只剩三个 Tab，手机上的歌单列表、行尾的
// ⋯ 菜单都只从「我的」进。
//
// 后半组是手机竖屏（360 / 320 逻辑宽）走真实导航的曲目页回归：共用曲目行
// 在这个宽度换紧凑布局（track_table.dart 文件头：序号 + 标题 +「艺术家 -
// 专辑」+ 行尾按钮），歌单 / 我喜欢的 / 最近播放 / 专辑 / 艺术家详情的标题、
// 移除、拖拽手柄都要在，不能溢出；二级页的页头是共用的列表头（名字在封面
// 旁边，AppBar 不重复写），专辑 / 艺术家详情多了「播放全部」（§7.3 落地注
// 「窄屏的列表头」）。
//
// 和 songs_page_test 同一立场（§10.2 的「不做 fake」对 UI 层同样成立）：
// 对真的 libyinxia_core.dll 跑——默认 Tab 就要建 SongsPage，绕不开核心。
// 没构建过核心的机器上整组跳过。FakeAsync 收尾坑同 songs_page_test 的
// 文件头注（teardown 不泵微任务 → fixture 不挂 addTearDown，body 里收）。
//
// 扫描进度（§7.4）那一条用例是例外：扫描状态走 scanStatusProvider 的替身——
// 对真核心也可以起一次真扫描，但在 FakeAsync 里要边 pump 边等后台线程，
// 想验的只是「状态说在扫时界面上有什么」，没必要。
import 'dart:async';

import 'package:flutter/gestures.dart' show PointerDeviceKind, kSecondaryButton;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'package:yinxia/core/models/library.dart';
import 'package:yinxia/features/library/data/library_repository.dart';
import 'package:yinxia/features/library/providers.dart';
import 'package:yinxia/features/playback/data/playback_repository.dart';
import 'package:yinxia/features/playlist/data/playlist_repository.dart';
import 'package:yinxia/ui/app_shell.dart';
import 'package:yinxia/ui/common/playlist_cover.dart';
import 'package:yinxia/ui/common/track_table.dart';
import 'package:yinxia/ui/common/views.dart';
import 'package:yinxia/ui/discover/discover_page.dart';
import 'package:yinxia/ui/library/album_detail_page.dart';
import 'package:yinxia/ui/library/albums_page.dart';
import 'package:yinxia/ui/library/artist_detail_page.dart';
import 'package:yinxia/ui/library/artists_page.dart';
import 'package:yinxia/ui/library/songs_page.dart';
import 'package:yinxia/ui/playback/player_bar.dart';
import 'package:yinxia/ui/playlist/favorites_page.dart';
import 'package:yinxia/ui/playlist/mine_page.dart';
import 'package:yinxia/ui/playlist/playlist_detail_page.dart';
import 'package:yinxia/ui/playlist/playlists_page.dart';
import 'package:yinxia/ui/playlist/recent_page.dart';
import 'package:yinxia/ui/settings/settings_page.dart';
import 'package:yinxia/ui/shell/window_frame.dart';
import 'package:yinxia/ui/theme/theme.dart';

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
    // 800×600，仍在窄屏分支（§7.1 的 <900px）里。[scanStatus] 给了就替掉
    // 真的扫描状态流（见文件头）。[player] 给了就用这一个假播放器（要断言
    // 「点了之后播放器收到什么」的用例自己拿着它）。
    Future<void> pumpShell(WidgetTester tester, CoreFixture f,
        {double? phoneWidth,
        Stream<ScanStatus>? scanStatus,
        ThemeData? theme,
        FakePlayer? player}) async {
      if (phoneWidth != null) {
        tester.view.devicePixelRatio = 1;
        tester.view.physicalSize = Size(phoneWidth, 740);
        addTearDown(tester.view.reset);
      }
      await tester.pumpWidget(ProviderScope(
        overrides: [
          coreClientProvider.overrideWithValue(f.core),
          ...(player ?? FakePlayer()).overrides,
          if (scanStatus != null)
            scanStatusProvider.overrideWith((ref) => scanStatus),
        ],
        child: MaterialApp(theme: theme, home: const AppShell()),
      ));
      await settle(tester);
    }

    /// 一份「正在扫」/「没在扫」的扫描状态（§7.4 的进度条只看 running、
    /// scanned、total）。
    ScanStatus scanStatus(
            {bool running = true, int scanned = 3, int total = 10}) =>
        ScanStatus(
          running: running,
          state: running ? 'running' : 'idle',
          scanId: 'scan-1',
          total: total,
          scanned: scanned,
          currentFile: '歌.mp3',
          added: 0,
          updated: 0,
          removed: 0,
          skipped: 0,
          skippedEncrypted: 0,
          needsMeta: 0,
          startedAt: 0,
          finishedAt: 0,
          error: '',
        );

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
      await pumpUntilScanFinishes(tester, f.core);
      return f;
    }

    testWidgets('窄屏三 Tab，默认落音乐库（歌曲），MiniPlayer 常驻', (tester) async {
      final f = await CoreFixture.open(registerTeardown: false);
      await pumpShell(tester, f);

      // 底部 Tab 三个：发现 / 音乐库 / 我的。
      expect(find.byType(NavigationDestination), findsNWidgets(3));
      expect(find.text('发现'), findsOneWidget);
      // 「音乐库」两处：页标题 + Tab 标签。
      expect(find.text('音乐库'), findsNWidgets(2));
      expect(find.text('我的'), findsOneWidget);
      // 没有单独的「播放列表」Tab：歌单列表在「我的」里。
      expect(find.text('播放列表'), findsNothing);

      // 默认 Tab 是音乐库，子分区默认歌曲。
      expect(find.byType(SongsPage), findsOneWidget);
      expect(find.byType(AlbumsPage), findsNothing);

      // 播放栏（MiniPlayer）压在底部 Tab 上面（§7.1 常驻）。
      expect(find.byType(PlayerBar), findsOneWidget);

      await f.finishInBody();
    });

    testWidgets('音乐库：标题行带曲目数，页内标签切歌曲/专辑/艺术家', (tester) async {
      final f = await scannedFixture(tester, tracks: 3);
      // 手机竖屏：曲目表不画列头（800 宽下宽布局的列头里也有一个「专辑」）。
      await pumpShell(tester, f, phoneWidth: 360);

      // 标题行和桌面那一行同一份信息：名字 + 曲目数（两处「音乐库」是页标题
      // 和底部 Tab）。没有文件夹——那是桌面的浏览方式。
      expect(find.text('音乐库'), findsNWidgets(2));
      expect(find.text('3 首'), findsOneWidget);
      expect(find.text('歌曲'), findsOneWidget);
      expect(find.text('专辑'), findsOneWidget);
      expect(find.text('艺术家'), findsOneWidget);
      expect(find.text('文件夹'), findsNothing);
      expect(find.byType(ChoiceChip), findsNothing);

      await tester.tap(find.text('专辑'));
      await settle(tester);
      expect(find.byType(AlbumsPage), findsOneWidget);
      expect(find.byType(SongsPage), findsNothing);
      // 标题行不随子分区走。
      expect(find.text('3 首'), findsOneWidget);

      await tester.tap(find.text('艺术家'));
      await settle(tester);
      expect(find.byType(ArtistsPage), findsOneWidget);

      // 回到歌曲。
      await tester.tap(find.text('歌曲'));
      await settle(tester);
      expect(find.byType(SongsPage), findsOneWidget);

      await f.finishInBody();
    });

    testWidgets('发现 Tab 进对应分区；手机上没有「播放列表」总览页，歌单列表只在「我的」里', (tester) async {
      final f = await CoreFixture.open(registerTeardown: false);
      await pumpShell(tester, f);

      await tester.tap(find.text('发现'));
      await settle(tester);
      // 「发现」Tab 默认落在「在线搜歌」，点「发现音乐」页签切换到开放曲库。
      expect(find.text('在线搜歌'), findsOneWidget);
      await tester.tap(find.text('发现音乐'));
      await settle(tester);
      expect(find.byType(DiscoverPage), findsOneWidget);
      // 桌面侧栏那页「播放列表」总览（带「新建歌单」按钮）不在手机上。
      expect(find.byType(PlaylistsPage), findsNothing);
      expect(find.text('新建歌单'), findsNothing);

      await tester.tap(find.text('我的'));
      await settle(tester);
      expect(find.byType(MinePage), findsOneWidget);
      expect(find.byType(PlaylistsPage), findsNothing);

      await f.finishInBody();
    });

    testWidgets('「我的」是一行图标入口：四项 push 二级页，返回回到「我的」；没有歌单时有一句提示', (tester) async {
      final f = await CoreFixture.open(registerTeardown: false);
      await pumpShell(tester, f);

      await tester.tap(find.text('我的'));
      await settle(tester);

      // 四个入口（圆底图标 + 名字）都在；一个歌单都没有时标题行下面是一句提示。
      expect(find.byType(MinePage), findsOneWidget);
      for (final entry in ['我喜欢的', '最近播放', '下载', '设置']) {
        expect(find.text(entry), findsOneWidget);
        expect(
            find.descendant(
                of: find.byType(MinePage), matching: find.text(entry)),
            findsOneWidget);
      }
      expect(find.text('创建的歌单'), findsOneWidget);
      expect(find.text('(0)'), findsOneWidget);
      expect(find.text('还没有歌单'), findsOneWidget);

      // push 的二级页带 AppBar（内容页自己没有 Scaffold）。
      await tester.tap(find.text('设置'));
      await settle(tester);
      expect(find.byType(SettingsPage), findsOneWidget);
      expect(find.byType(BackButton), findsOneWidget);

      await tester.pageBack();
      await settle(tester);
      expect(find.byType(SettingsPage), findsNothing);
      // 回到「我的」，而不是切去别的 Tab。
      expect(find.byType(MinePage), findsOneWidget);
      expect(find.text('我喜欢的'), findsOneWidget);

      await f.finishInBody();
    });

    testWidgets('「我的」直接列歌单：名字和首数、行首是封面，点进详情；标题行的「+」新建', (tester) async {
      final f = await scannedFixture(tester, tracks: 3);
      final items = (await LibraryRepository(f.core).queryTracks()).items;
      final playlists = PlaylistRepository(f.core);
      final id = await playlists.create('夜跑');
      await playlists.addItems(id, [for (final t in items) t.id]);
      await playlists.create('空的');
      await pumpShell(tester, f, phoneWidth: 360);

      await tester.tap(find.text('我的'));
      await settle(tester);

      // 标题行带着歌单数；每个歌单一行：封面 + 名字 + 首数（空歌单不写首数）。
      expect(find.text('创建的歌单'), findsOneWidget);
      expect(find.text('(2)'), findsOneWidget);
      expect(find.text('夜跑'), findsOneWidget);
      expect(find.text('3 首'), findsOneWidget);
      expect(find.text('空的'), findsOneWidget);
      expect(
        find.descendant(
            of: find.byType(MinePage), matching: find.byType(PlaylistTile)),
        findsNWidgets(2),
      );
      expect(
        find.descendant(
            of: find.byType(MinePage), matching: find.byType(PlaylistCover)),
        findsNWidgets(2),
      );
      expect(find.text('还没有歌单'), findsNothing);
      expect(tester.takeException(), isNull);

      // 并掉「播放列表」Tab 之后，行尾的 ⋯ 是手机上改歌单（重命名 / 仅本机 /
      // 删除）的唯一入口：菜单照旧出得来。点空白处关掉。
      await tester.tap(
        find.descendant(
            of: find.widgetWithText(ListTile, '夜跑'),
            matching: find.byType(PopupMenuButton<String>)),
      );
      await settle(tester);
      expect(find.text('重命名'), findsOneWidget);
      expect(find.text('删除'), findsOneWidget);
      await tester.tapAt(const Offset(5, 5));
      await settle(tester);
      expect(find.text('重命名'), findsNothing);

      // 点一行进详情：手机上是 push 的二级路由，带返回键；返回回到「我的」。
      await tester.tap(find.text('夜跑'));
      await settle(tester);
      expect(find.byType(PlaylistDetailPage), findsOneWidget);
      expect(find.byType(BackButton), findsOneWidget);
      await tester.pageBack();
      await settle(tester);
      expect(find.byType(PlaylistDetailPage), findsNothing);
      expect(find.text('夜跑'), findsOneWidget);

      // 标题行的「+」新建歌单，列表和标题行里的数跟着变。
      await tester.tap(find.byTooltip('新建歌单'));
      await settle(tester);
      await tester.enterText(
        find.descendant(
            of: find.byType(AlertDialog), matching: find.byType(TextField)),
        '路上听',
      );
      await tester.tap(find.text('确定'));
      await settle(tester);
      expect(find.text('路上听'), findsOneWidget);
      expect(find.text('(3)'), findsOneWidget);
      expect(tester.takeException(), isNull);

      await f.finishInBody();
    });

    testWidgets('320 宽：「我的」的四个入口和歌单行不溢出；底栏没有「药丸」、高 56', (tester) async {
      final f = await scannedFixture(tester, tracks: 2);
      final items = (await LibraryRepository(f.core).queryTracks()).items;
      final playlists = PlaylistRepository(f.core);
      final id = await playlists.create('一个名字特别特别特别长的歌单');
      await playlists.addItems(id, [items.first.id]);
      // 带上真的主题：底栏那几条断言查的是主题里的令牌。
      await pumpShell(tester, f, phoneWidth: 320, theme: buildYxDarkTheme());

      await tester.tap(find.text('我的'));
      await settle(tester);

      for (final entry in ['我喜欢的', '最近播放', '下载', '设置']) {
        final rect = tester.getRect(find.text(entry));
        expect(rect.left, greaterThanOrEqualTo(0));
        expect(rect.right, lessThanOrEqualTo(320));
      }
      expect(find.text('1 首'), findsOneWidget);
      // 名字太长就省略，不把行尾的 ⋯ 顶出屏幕。
      expect(tester.getRect(find.text('一个名字特别特别特别长的歌单')).right,
          lessThanOrEqualTo(320));
      expect(tester.getRect(find.byType(MinePage)).bottom,
          lessThanOrEqualTo(tester.getRect(find.byType(PlayerBar)).top));
      expect(tester.takeException(), isNull);

      // 网易云手机端的底栏：选中的那一项只是图标和字变主色，没有 Material
      // 那颗药丸；高度也比默认的 80 矮。深浅两套都是。
      for (final theme in [buildYxDarkTheme(), buildYxLightTheme()]) {
        expect(theme.navigationBarTheme.indicatorColor, Colors.transparent);
        expect(theme.navigationBarTheme.height, 56);
      }
      expect(tester.getSize(find.byType(NavigationBar)).height, 56);

      await f.finishInBody();
    });

    testWidgets('扫描时内容区顶部有进度条（窄屏没有侧边栏），换个 Tab 还在，扫完收起', (tester) async {
      // 宽屏的扫描进度挂在侧边栏底部；窄屏没有侧边栏，挂在内容区最上面，
      // 三个 Tab 都看得见。没在扫的时候不占地方。
      final f = await CoreFixture.open(registerTeardown: false);
      final scan = StreamController<ScanStatus>();
      addTearDown(scan.close);
      await pumpShell(tester, f, phoneWidth: 360, scanStatus: scan.stream);

      expect(find.text('扫描中 3/10'), findsNothing);
      expect(find.byTooltip('取消扫描'), findsNothing);

      // 进度条里有一个一直在转的圈，pumpAndSettle 等不到「静止」：进度条在的
      // 这几步只固定泵两帧。
      Future<void> pumpFrames() async {
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
      }

      scan.add(scanStatus());
      await pumpFrames();
      expect(find.text('扫描中 3/10'), findsOneWidget);
      expect(find.byTooltip('取消扫描'), findsOneWidget);
      // 在「音乐库」标题上面，没有出屏，360 宽也不溢出。
      final strip = tester.getRect(find.byType(ScanProgressStrip));
      expect(strip.top, greaterThanOrEqualTo(0));
      expect(strip.bottom,
          lessThanOrEqualTo(tester.getRect(find.text('音乐库').first).top));
      expect(strip.left, greaterThanOrEqualTo(0));
      expect(strip.right, lessThanOrEqualTo(360));

      // 切到别的 Tab：进度条不属于哪一个分区，照样在。
      await tester.tap(find.text('我的'));
      await pumpFrames();
      expect(find.text('扫描中 3/10'), findsOneWidget);

      // 取消按钮接的是 library.scan.cancel（当前没有扫描在跑，核心返回 false
      // 不是错误，§15.6），不抛异常。
      await tester.tap(find.byTooltip('取消扫描'));
      await pumpFrames();
      expect(tester.takeException(), isNull);

      // 拖宽到桌面布局：只剩侧边栏底部那一条，不会多出第二条；拖回来还在顶部。
      tester.view.physicalSize = const Size(1280, 740);
      await pumpFrames();
      expect(find.text('扫描中 3/10'), findsOneWidget);
      tester.view.physicalSize = const Size(360, 740);
      await pumpFrames();
      expect(find.text('扫描中 3/10'), findsOneWidget);
      expect(tester.getRect(find.byType(ScanProgressStrip)).top,
          lessThanOrEqualTo(tester.getRect(find.text('我的').first).top));

      // 扫完收起。
      scan.add(scanStatus(running: false));
      await settle(tester);
      expect(find.text('扫描中 3/10'), findsNothing);
      expect(find.byTooltip('取消扫描'), findsNothing);

      await f.finishInBody();
    });

    testWidgets('360 宽：歌单详情是紧凑行，移除和拖拽手柄都在', (tester) async {
      final f = await scannedFixture(tester, tracks: 3);
      final items = (await LibraryRepository(f.core).queryTracks()).items;
      final playlists = PlaylistRepository(f.core);
      final id = await playlists.create('夜跑');
      await playlists.addItems(id, [for (final t in items) t.id]);
      await pumpShell(tester, f, phoneWidth: 360);

      // 「我的」→ 「夜跑」→ 详情。手机上是 push 的二级路由，带返回键。
      await tester.tap(find.text('我的'));
      await settle(tester);
      await tester.tap(find.text('夜跑'));
      await settle(tester);
      expect(find.byType(PlaylistDetailPage), findsOneWidget);
      expect(find.byType(BackButton), findsOneWidget);

      // 三行都是紧凑行：左边序号、标题；桌面表头不画。本机的曲目不带来源
      // 标签（只有远程音乐源的曲目标）。
      expect(find.byType(TrackRow), findsNWidgets(3));
      expect(tester.getSize(find.byType(TrackTableHeader)), Size.zero);
      expect(find.text('标题'), findsNothing);
      expect(find.textContaining('本机'), findsNothing);
      expect(find.text('1'), findsOneWidget);
      expect(find.text('3'), findsOneWidget);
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
      // 页头自带名字（封面旁边），AppBar 只有返回键、不重复写标题。
      expect(find.byType(TrackListHeader), findsOneWidget);
      expect(find.text('我喜欢的'), findsOneWidget);
      expect(find.text('1'), findsOneWidget);
      expect(find.text('2'), findsOneWidget);
      expect(find.byTooltip('取消收藏'), findsNWidgets(2));
      expect(find.byIcon(Icons.more_vert), findsNWidgets(2));
      expect(tester.takeException(), isNull);
      await tester.pageBack();
      await settle(tester);

      // 最近播放：头部「播放全部」+ 时间并进小字；AppBar 同样不重复写标题
      // （「最近播放」只有页头那一处）。
      await tester.tap(find.text('最近播放'));
      await settle(tester);
      expect(find.byType(RecentPage), findsOneWidget);
      expect(find.byType(TrackRow), findsNWidgets(2));
      expect(find.text('标题'), findsNothing);
      expect(find.text('最近播放'), findsOneWidget);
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

    testWidgets('360 宽：专辑详情是紧凑行，页头有「播放全部」，点了整张入队', (tester) async {
      final f = await scannedFixture(tester);
      final items = (await LibraryRepository(f.core).queryTracks()).items;
      // 曲目给得出路径，「播放全部」才停在第一首上（不在库里的会一首首跳过去）。
      final player = FakePlayer(paths: (_) => 'C:/music/01.wav');
      await pumpShell(tester, f, phoneWidth: 360, player: player);

      // 音乐库 → 「专辑」标签 → 卡片 → 详情（push 的二级路由）。
      await tester.tap(find.text('专辑'));
      await settle(tester);
      expect(find.text('未知专辑'), findsOneWidget);
      await tester.tap(find.text('未知专辑'));
      await settle(tester);
      expect(find.byType(AlbumDetailPage), findsOneWidget);
      expect(find.byType(TrackRow), findsNWidgets(2));
      expect(find.text('标题'), findsNothing);
      // 页头是共用的列表头（小封面 + 名字 + 「播放全部」）；名字只在页头那一处，
      // AppBar 不重复写。本机的曲目不带来源标签，行左边是序号。
      expect(find.byType(TrackListHeader), findsOneWidget);
      expect(find.text('未知专辑'), findsOneWidget);
      expect(find.text('播放全部'), findsOneWidget);
      expect(find.textContaining('本机'), findsNothing);
      expect(find.text('1'), findsOneWidget);
      expect(find.text('2'), findsOneWidget);
      expect(tester.takeException(), isNull);

      // 点「播放全部」：整张专辑按页面顺序入队、从第一首开始。播放是 真
      // 异步（假后端也要走事件循环），放进 runAsync 里点、里面读结果。
      await tester.runAsync(() async {
        await tester.tap(find.text('播放全部'));
        for (var i = 0; i < 20; i++) {
          await tester.pump(const Duration(milliseconds: 50));
          await Future<void>.delayed(const Duration(milliseconds: 20));
        }
      });
      expect(player.service.queueIds, hasLength(2));
      expect(
        player.service.queueIds.toSet(),
        items.map((t) => t.id).toSet(),
      );

      await tester.runAsync(f.finishInBody);
    });

    testWidgets('360 宽：艺术家详情的页头是圆头像 + 名字 + 「播放全部」', (tester) async {
      final f = await scannedFixture(tester);
      await pumpShell(tester, f, phoneWidth: 360);

      await tester.tap(find.text('艺术家'));
      await settle(tester);
      // 艺术家列表那一处（没标签的散曲归到「未知艺术家」）。
      expect(find.text('未知艺术家'), findsOneWidget);
      await tester.tap(find.text('未知艺术家'));
      await settle(tester);
      expect(find.byType(ArtistDetailPage), findsOneWidget);
      expect(find.byType(TrackRow), findsNWidgets(2));
      expect(find.text('标题'), findsNothing);
      // 名字只在页头那一处（AppBar 不重复写）；下面有「播放全部」。
      expect(find.byType(TrackListHeader), findsOneWidget);
      expect(find.text('未知艺术家'), findsOneWidget);
      expect(find.text('播放全部'), findsOneWidget);
      expect(find.text('1'), findsOneWidget);
      expect(tester.takeException(), isNull);

      await f.finishInBody();
    });

    testWidgets('桌面宽度：专辑 / 艺术家详情的页头也有「播放全部」，AppBar 照旧写名字', (tester) async {
      final f = await scannedFixture(tester);
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(1280, 740);
      addTearDown(tester.view.reset);
      await pumpShell(tester, f);

      // 顶栏那排标签在曲目表的列头前面（宽布局的列头里也有「专辑」「艺术家」）。
      await tester.tap(find.text('专辑').first);
      await settle(tester);
      await tester.tap(find.text('未知专辑').last);
      await settle(tester);
      expect(find.byType(AlbumDetailPage), findsOneWidget);
      // 宽屏：AppBar 的标题一处 + 页头自己的名字一处。
      expect(find.text('未知专辑'), findsNWidgets(2));
      expect(find.text('播放全部'), findsOneWidget);
      await tester.pageBack();
      await settle(tester);

      await tester.tap(find.text('艺术家').first);
      await settle(tester);
      await tester.tap(find.text('未知艺术家').last);
      await settle(tester);
      expect(find.byType(ArtistDetailPage), findsOneWidget);
      expect(find.text('未知艺术家'), findsNWidgets(2));
      expect(find.text('播放全部'), findsOneWidget);

      await f.finishInBody();
    });

    testWidgets('二级页只盖住内容区：迷你播放栏还在，底部 Tab 让位；返回后回来', (tester) async {
      final f = await scannedFixture(tester);
      await pumpShell(tester, f, phoneWidth: 360);

      expect(find.byType(NavigationBar), findsOneWidget);
      await tester.tap(find.text('我的'));
      await settle(tester);
      await tester.tap(find.text('最近播放'));
      await settle(tester);
      expect(find.byType(RecentPage), findsOneWidget);

      // 迷你播放栏还在底下，二级页不盖它；底部 Tab 不画了（只留返回键）。
      expect(find.byType(PlayerBar), findsOneWidget);
      expect(find.byType(NavigationBar), findsNothing);
      expect(tester.getRect(find.byType(RecentPage)).bottom,
          lessThanOrEqualTo(tester.getRect(find.byType(PlayerBar)).top));
      // 全局的层数记上了：自绘标题栏那一条要让出来给二级页的 AppBar 点。
      final container =
          ProviderScope.containerOf(tester.element(find.byType(AppShell)));
      expect(container.read(routeDepthProvider), 1);

      await tester.pageBack();
      await settle(tester);
      expect(find.byType(NavigationBar), findsOneWidget);
      expect(container.read(routeDepthProvider), 0);

      await f.finishInBody();
    });

    testWidgets('系统返回：内容区上有二级页时先退它；退到根再按不做事', (tester) async {
      final f = await scannedFixture(tester);
      await pumpShell(tester, f, phoneWidth: 360);
      await tester.tap(find.text('我的'));
      await settle(tester);
      await tester.tap(find.text('设置'));
      await settle(tester);
      expect(find.byType(SettingsPage), findsOneWidget);

      await tester.binding.handlePopRoute();
      await settle(tester);
      expect(find.byType(SettingsPage), findsNothing);
      expect(find.byType(MinePage), findsOneWidget);

      // 内容区的根那一页退不掉（不是 Android，这里也不该有别的事发生）：
      // 还在「我的」，Tab 还在。
      await tester.binding.handlePopRoute();
      await settle(tester);
      expect(find.byType(MinePage), findsOneWidget);
      expect(find.byType(NavigationBar), findsOneWidget);
      expect(tester.takeException(), isNull);

      await f.finishInBody();
    });

    testWidgets('窗口从窄拖到宽：二级页的层数退回 0；再拖回来内容区只剩根那一页', (tester) async {
      final f = await scannedFixture(tester);
      await pumpShell(tester, f, phoneWidth: 360);
      await tester.tap(find.text('我的'));
      await settle(tester);
      await tester.tap(find.text('设置'));
      await settle(tester);
      final container =
          ProviderScope.containerOf(tester.element(find.byType(AppShell)));
      expect(container.read(routeDepthProvider), 1);

      tester.view.physicalSize = const Size(1280, 740);
      await settle(tester);
      // 宽屏是另一套布局（侧栏 + 顶栏），窄屏的二级页跟着内容区一起没了。
      expect(find.byType(SettingsPage), findsNothing);
      expect(find.byType(NavigationBar), findsNothing);
      expect(container.read(routeDepthProvider), 0);

      tester.view.physicalSize = const Size(360, 740);
      await settle(tester);
      // 回到窄屏：还停在「我的」，二级页没有了，底部 Tab 回来。
      expect(find.byType(MinePage), findsOneWidget);
      expect(find.byType(SettingsPage), findsNothing);
      expect(find.byType(NavigationBar), findsOneWidget);
      expect(container.read(routeDepthProvider), 0);

      await f.finishInBody();
    });

    testWidgets('二级页里的右键菜单开在鼠标处：内容区上面有状态栏留白也不偏', (tester) async {
      final f = await scannedFixture(tester);
      final items = (await LibraryRepository(f.core).queryTracks()).items;
      final playlists = PlaylistRepository(f.core);
      for (final t in items) {
        await playlists.setFavorite(t.id, true);
      }
      await pumpShell(tester, f, phoneWidth: 360);
      // 状态栏留白：内容区（和它自己那一层 overlay）从 y=24 开始。
      tester.view.padding = const FakeViewPadding(top: 24);
      await settle(tester);

      await tester.tap(find.text('我的'));
      await settle(tester);
      await tester.tap(find.text('我喜欢的'));
      await settle(tester);
      expect(find.byType(FavoritesPage), findsOneWidget);
      // 二级页的 AppBar 让过一次状态栏（上沿在 24、高 56），不重复让。
      expect(tester.getRect(find.byType(AppBar)).top, 24);
      expect(tester.getSize(find.byType(AppBar)).height, 56);
      expect(tester.getRect(find.byType(FavoritesPage)).top, 80);

      // 鼠标右键点第一行的标题。
      final at = tester.getCenter(find.text(items.first.title));
      final mouse = await tester.createGesture(
          kind: PointerDeviceKind.mouse, buttons: kSecondaryButton);
      await mouse.down(at);
      await mouse.up();
      await settle(tester);

      // 菜单的左上角就是按下鼠标的地方：菜单开在内容区那一层 overlay 上
      // （它从 y=24 开始），位置要按它算，不是按整窗。
      final menu = find
          .ancestor(of: find.text('播放'), matching: find.byType(Material))
          .first;
      expect((tester.getTopLeft(menu) - at).distance, lessThan(0.5));
      expect(tester.takeException(), isNull);

      await f.finishInBody();
    });
  });
}
