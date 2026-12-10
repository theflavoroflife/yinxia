// §10.2 的 M4 widget 用例：红心收藏 → 我喜欢的、歌曲行 ⋯ 加歌单 →
// 播放列表 → 详情 → 移除。和 songs_page_test 一样对着**真的**
// libyinxia_core.dll 跑（不 fake 核心，理由见那个文件的头部注释）。
//
// 拖拽排序这里不测手势：ReorderableListView 的手势模拟脆，按住显式手柄
// 拖一次的用例在 app_shell_mobile_test（360 宽，2026-12-04 起）；
// moveItem 的 before/after 语义在 repositories_test 的
// 「playlists round-trip through create, add, move and remove」里
// 已经按数据层验过；这里只管 UI 的接线。
//
// 末尾还有一条歌单封面的（§7.2 落地注「歌单封面」）：头几首的封面从核心里
// 查出来、真的解码成图，所以要对着真核心和真的封面文件跑。
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart'
    show TargetPlatform, debugDefaultTargetPlatformOverride;
import 'package:flutter/gestures.dart' show PointerDeviceKind, kSecondaryButton;
import 'package:flutter/services.dart' show LogicalKeyboardKey;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'package:yinxia/config/app_config.dart';
import 'package:yinxia/config/providers.dart' show appConfigProvider;
import 'package:yinxia/features/library/data/library_repository.dart';
import 'package:yinxia/features/sync/providers.dart' show syncSchedulerProvider;
import 'package:yinxia/features/library/providers.dart';
import 'package:yinxia/features/playback/data/playback_repository.dart';
import 'package:yinxia/features/playlist/data/playlist_repository.dart';
import 'package:yinxia/ui/app_shell.dart';
import 'package:yinxia/ui/common/playlist_cover.dart';
import 'package:yinxia/ui/common/track_selection.dart';
import 'package:yinxia/ui/common/track_table.dart';
import 'package:yinxia/ui/playback/player_bar.dart';
import 'package:yinxia/ui/playlist/favorites_page.dart';
import 'package:yinxia/ui/playlist/playlist_detail_page.dart';
import 'package:yinxia/ui/shell/sidebar.dart';
import 'package:yinxia/ui/shell/top_bar.dart';

import '../core_test_util.dart';
import '../fake_player.dart';

void main() {
  group('AppShell / playlist pages',
      skip: coreLibraryAvailable ? null : kNoCoreLibraryReason, () {
    // 桌面壳（≥900px）：我喜欢的/播放列表只在 rail 里进（移动端的完整
    // 导航是 M5 的事），所以这组用例全部跑宽布局。
    Future<void> pumpWideShell(WidgetTester tester, CoreFixture f) async {
      tester.view.physicalSize = const Size(1280, 720);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      await tester.pumpWidget(ProviderScope(
        overrides: [
          coreClientProvider.overrideWithValue(f.core),
          ...fakePlayerOverrides(),
        ],
        child: const MaterialApp(home: AppShell()),
      ));
      await tester.pumpAndSettle(
        const Duration(milliseconds: 200),
        EnginePhase.sendSemanticsUpdate,
        const Duration(seconds: 1),
      );
    }

    Future<CoreFixture> scannedFixture(WidgetTester tester) async {
      final f = await CoreFixture.open(registerTeardown: false);
      for (var i = 1; i <= 2; i++) {
        writeWav(f.sub('music/One/${i.toString().padLeft(2, '0')}.wav'));
      }
      final repo = LibraryRepository(f.core);
      await repo.addRoot(f.sub('music'));
      await repo.startScan();
      await pumpUntilScanFinishes(tester, f.core);
      return f;
    }

    Future<void> settle(WidgetTester tester) => tester.pumpAndSettle(
          const Duration(milliseconds: 200),
          EnginePhase.sendSemanticsUpdate,
          const Duration(seconds: 1),
        );

    testWidgets('点红心收藏后，我喜欢的页里出现该曲', (tester) async {
      final f = await scannedFixture(tester);
      await pumpWideShell(tester, f);

      // 两行各一颗空心红心。点第一颗（收藏）。
      expect(find.byTooltip('收藏'), findsNWidgets(2));
      await tester.tap(find.byTooltip('收藏').first);
      await settle(tester);
      // 变实心、tooltip 换向（favoriteIdsProvider 失效重查的链路）。
      expect(find.byTooltip('收藏'), findsOneWidget);
      expect(find.byTooltip('取消收藏'), findsOneWidget);

      // 从 rail 进「我喜欢的」：那条曲在列表里，空状态消失。
      await tester.tap(find.text('我喜欢的'));
      await settle(tester);
      expect(find.text('还没有收藏'), findsNothing);
      // 两首几乎同时入库、哪首在第一行不保证，两条标题里命中一条即可。
      expect(
        find.text('01').evaluate().isNotEmpty ||
            find.text('02').evaluate().isNotEmpty,
        isTrue,
      );

      await f.finishInBody();
    });

    testWidgets('从 ⋯ 菜单新建歌单并加入，详情页能移除条目', (tester) async {
      final f = await scannedFixture(tester);
      await pumpWideShell(tester, f);

      // 第一行的 ⋯ →「加入歌单…」。
      await tester.tap(find.byIcon(Icons.more_vert).first);
      await settle(tester);
      await tester.tap(find.text('加入歌单…'));
      await settle(tester);

      // 空库还没有歌单：对话框里只有「新建歌单…」一条路。
      await tester.tap(find.text('新建歌单…'));
      await settle(tester);
      // 歌曲页顶上的搜索框也是 TextField：只认对话框里那个。
      await tester.enterText(
        find.descendant(
            of: find.byType(AlertDialog), matching: find.byType(TextField)),
        '夜跑',
      );
      await tester.tap(find.text('确定'));
      await settle(tester);

      // rail 进「播放列表」：新建的「夜跑」在列表里，点进详情。
      await tester.tap(find.text('播放列表'));
      await settle(tester);
      // 「夜跑」两处：侧栏「歌单」组里直接列着它（2026-12-02 起），加上
      // 这一页的列表行。点的是列表里那一行（在侧栏之后）。
      expect(find.text('夜跑'), findsNWidgets(2));
      final sidebar = find.byType(YxSidebar);
      final overviewLabel =
          find.descendant(of: sidebar, matching: find.text('播放列表'));
      final playlistLabel =
          find.descendant(of: sidebar, matching: find.text('夜跑'));
      final overviewRow =
          find.ancestor(of: overviewLabel, matching: find.byType(InkWell));
      final playlistRow =
          find.ancestor(of: playlistLabel, matching: find.byType(InkWell));
      expect(
          find.descendant(
              of: overviewRow,
              matching: find.byIcon(Icons.format_list_bulleted)),
          findsOneWidget);
      expect(
          find.descendant(
              of: playlistRow,
              matching: find.byIcon(Icons.queue_music_outlined)),
          findsOneWidget);
      expect(tester.widget<Text>(playlistLabel).style!.fontSize,
          lessThan(tester.widget<Text>(overviewLabel).style!.fontSize!));
      final topBar = find.byType(YxTopBar);
      final playerBar = find.byType(PlayerBar);
      final detail = find.byType(PlaylistDetailPage);
      final navigator = tester.state<NavigatorState>(find.byType(Navigator));
      await tester.tap(find.text('夜跑').last);
      await settle(tester);

      // 详情铺满壳的顶栏与播放栏之间，隐藏总览标题和新建按钮。
      expect(navigator.canPop(), isFalse);
      expect(find.text('播放列表'), findsOneWidget); // 侧栏入口
      expect(find.text('新建歌单'), findsNothing);
      expect(tester.getRect(detail).left,
          greaterThanOrEqualTo(tester.getRect(sidebar).right));
      expect(tester.getTopLeft(detail).dy, tester.getBottomLeft(topBar).dy);
      expect(tester.getBottomLeft(detail).dy, tester.getTopLeft(playerBar).dy);
      expect(tester.widget<YxSidebar>(sidebar).selectedPlaylistId, isNotNull);
      // 刚加进去的那首在（标题回退到文件名）。
      expect(find.text('歌单还是空的'), findsNothing);
      expect(
        find.text('01').evaluate().isNotEmpty ||
            find.text('02').evaluate().isNotEmpty,
        isTrue,
      );

      // 行尾 ✕ 移除条目 → 回到空状态（removeItems + invalidate 链路）。
      await tester.tap(find.byIcon(Icons.close));
      await settle(tester);
      expect(find.text('歌单还是空的'), findsOneWidget);

      await tester.tap(find.byType(BackButton));
      await settle(tester);
      expect(detail, findsNothing);
      expect(tester.widget<YxSidebar>(sidebar).selectedPlaylistId, isNull);
      expect(find.text('播放列表'), findsNWidgets(2));
      expect(find.text('新建歌单'), findsOneWidget);

      // 从侧栏进入同一个歌单也留在壳内。
      await tester.tap(find.descendant(of: sidebar, matching: find.text('夜跑')));
      await settle(tester);
      expect(detail, findsOneWidget);
      expect(navigator.canPop(), isFalse);
      await tester
          .tap(find.descendant(of: sidebar, matching: find.text('播放列表')));
      await settle(tester);
      expect(detail, findsNothing);

      await f.finishInBody();
    });

    testWidgets('桌面端歌单详情：✕ 不被框架默认的拖拽手柄盖住，整行长按仍可拖', (tester) async {
      // 用例缺省按 Android 跑（FLUTTER_TEST 下 defaultTargetPlatform 是
      // android），框架的默认手柄只在桌面分支往行尾叠图标，这里切到
      // Windows 才测得到那一支。
      debugDefaultTargetPlatformOverride = TargetPlatform.windows;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);

      final f = await scannedFixture(tester);
      final items = (await LibraryRepository(f.core).queryTracks()).items;
      final playlists = PlaylistRepository(f.core);
      final id = await playlists.create('夜跑');
      await playlists.addItems(id, [for (final t in items) t.id]);
      await pumpWideShell(tester, f);

      await tester.tap(find.text('播放列表'));
      await settle(tester);
      await tester.tap(find.text('夜跑').last);
      await settle(tester);

      // 两行各一个显式手柄；框架叠在行尾、盖住 ✕ 右半的那个没有了。
      // 整行长按拖拽（手机上的主要方式）是自己包的，照旧在。
      expect(find.byIcon(Icons.drag_handle), findsNWidgets(2));
      expect(find.byType(ReorderableDragStartListener), findsNWidgets(2));
      expect(
          find.byType(ReorderableDelayedDragStartListener), findsNWidgets(2));
      expect(find.byTooltip('从歌单移除'), findsNWidgets(2));
      expect(tester.takeException(), isNull);

      await f.finishInBody();
    });

    testWidgets('歌单详情：Ctrl 多选几行，右键的「从歌单移除」把选中的一起移除', (tester) async {
      final f = await scannedFixture(tester);
      final items = (await LibraryRepository(f.core).queryTracks()).items;
      final playlists = PlaylistRepository(f.core);
      final id = await playlists.create('夜跑');
      await playlists.addItems(id, [for (final t in items) t.id]);
      await pumpWideShell(tester, f);

      await tester.tap(find.text('播放列表'));
      await settle(tester);
      await tester.tap(find.text('夜跑').last);
      await settle(tester);

      final rows = find.byType(TrackRow);
      expect(rows, findsNWidgets(2));
      final container =
          ProviderScope.containerOf(tester.element(find.byType(AppShell)));

      // 点第一行，Ctrl 点第二行（每一下新的一根指针）。
      Future<void> click(Finder row, {bool control = false}) async {
        if (control) {
          await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
        }
        final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
        await mouse.down(tester.getRect(row).center);
        await mouse.up();
        if (control) {
          await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
        }
        await tester.pump(const Duration(milliseconds: 400));
      }

      await click(rows.first);
      await click(rows.last, control: true);
      expect(container.read(trackSelectionProvider).ids,
          {for (final t in items) t.id});

      // 右键点在选中的行上（偏左一点，避开行尾按钮）：菜单对两条都生效。
      final right = await tester.createGesture(
          kind: PointerDeviceKind.mouse, buttons: kSecondaryButton);
      await right.down(tester.getRect(rows.last).center - const Offset(120, 0));
      await right.up();
      await settle(tester);
      expect(container.read(trackSelectionProvider).ids,
          {for (final t in items) t.id});
      expect(find.text('从歌单移除'), findsOneWidget);
      await tester.tap(find.text('从歌单移除'));
      await settle(tester);

      // 两条都没了；表空了，选中跟着清掉。
      expect(find.text('歌单还是空的'), findsOneWidget);
      expect(rows, findsNothing);
      expect(container.read(trackSelectionProvider).isEmpty, isTrue);
      expect((await playlists.items(id)).length, 0);

      await f.finishInBody();
    });

    testWidgets('桌面端：鼠标单击歌曲行只是选中，双击才去播；侧栏换页清掉选中', (tester) async {
      final f = await scannedFixture(tester);
      await pumpWideShell(tester, f);
      final container =
          ProviderScope.containerOf(tester.element(find.byType(AppShell)));
      final row = find.byType(TrackRow).first;

      // 每一下都是新的一根指针（和真实使用一致：双击识别器还攥着上一下
      // 的擂台，复用同一个手势会撞上框架的断言）。
      Future<void> click() async {
        final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
        await mouse.down(tester.getRect(row).center);
        await mouse.up();
      }

      await click();
      await tester.pump(const Duration(milliseconds: 400));
      await settle(tester);
      // 只选中。没走到播放：假后端给不出路径，真去播了壳会提示「无法播放」。
      expect(container.read(selectedTrackIdProvider),
          tester.widget<TrackRow>(row).track.id);
      expect(find.textContaining('无法播放'), findsNothing);

      // 侧栏换页：选中只属于刚才那一页。
      await tester.tap(find.text('我喜欢的'));
      await settle(tester);
      expect(container.read(selectedTrackIdProvider), isNull);

      // 回到歌曲页，双击：真的去播了（从这一首起入队）。
      await tester.tap(find.text('音乐库'));
      await settle(tester);
      expect(find.textContaining('无法播放'), findsNothing);
      await click();
      await tester.pump(const Duration(milliseconds: 100));
      await click();
      await settle(tester);
      expect(find.textContaining('无法播放'), findsWidgets);

      await f.finishInBody();
    });

    testWidgets('同步关着：新建对话框没有「仅本机」，详情页没有歌单菜单', (tester) async {
      final f = await scannedFixture(tester);
      // 先建好歌单再起壳：playlist.* 不发事件，壳起来之后再建，侧栏 / 列表不知道。
      final items = (await LibraryRepository(f.core).queryTracks()).items;
      final playlists = PlaylistRepository(f.core);
      final id = await playlists.create('夜跑');
      await playlists.addItems(id, [items.first.id]);
      await pumpWideShell(tester, f);

      await tester.tap(find.byTooltip('新建歌单'));
      await settle(tester);
      expect(find.text('仅本机（不同步到其他设备）'), findsNothing);
      await tester.tap(find.text('取消'));
      await settle(tester);

      await tester.tap(find.text('播放列表'));
      await settle(tester);
      // 列表行尾的 ⋯（PopupMenuButton 缺省图标按平台变：用例缺省是 android）。
      await tester.tap(find.descendant(
          of: find.widgetWithText(ListTile, '夜跑'),
          matching: find.byType(PopupMenuButton<String>)));
      await settle(tester);
      expect(find.text('重命名'), findsOneWidget);
      expect(find.text('设为仅本机'), findsNothing);
      expect(find.text('开始同步'), findsNothing);
      // 点空白处关掉菜单。
      await tester.tapAt(const Offset(5, 5));
      await settle(tester);

      // 详情页顶栏也没有那个菜单。
      await tester.tap(find.text('夜跑').last);
      await settle(tester);
      expect(find.byType(PlaylistDetailPage), findsOneWidget);
      expect(find.byTooltip('歌单操作'), findsNothing);

      await f.finishInBody();
    });

    testWidgets('同步开着：新建可勾「仅本机」→ 侧栏 / 详情小锁；「开始同步」换 id 后还停在这个歌单',
        (tester) async {
      final f = await scannedFixture(tester);
      final config = AppConfig.forTesting()..syncMode = SyncMode.mailbox;
      tester.view.physicalSize = const Size(1280, 720);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      // 同步开着只是为了让「仅本机」的入口露出来；调度器不建（没有密钥，也没必要跑）。
      await tester.pumpWidget(ProviderScope(
        overrides: [
          coreClientProvider.overrideWithValue(f.core),
          ...fakePlayerOverrides(),
          appConfigProvider.overrideWithValue(config),
          syncSchedulerProvider.overrideWithValue(null),
        ],
        child: const MaterialApp(home: AppShell()),
      ));
      await settle(tester);

      // 侧栏「歌单」组的 + → 对话框里有「仅本机」复选框。
      await tester.tap(find.byTooltip('新建歌单'));
      await settle(tester);
      expect(find.text('仅本机（不同步到其他设备）'), findsOneWidget);
      await tester.enterText(
        find.descendant(
            of: find.byType(AlertDialog), matching: find.byType(TextField)),
        '秘密',
      );
      await tester.tap(find.text('仅本机（不同步到其他设备）'));
      await tester.pump();
      await tester.tap(find.text('确定'));
      await settle(tester);

      final playlists = PlaylistRepository(f.core);
      final created =
          (await playlists.list()).singleWhere((p) => p.name == '秘密');
      expect(created.localOnly, isTrue);
      // 侧栏那条带小锁（悬停提示说明它不同步）。
      final sidebar = find.byType(YxSidebar);
      final row = find.descendant(of: sidebar, matching: find.text('秘密'));
      expect(
          find.descendant(
              of: sidebar,
              matching: find.byIcon(Icons.phonelink_lock_outlined)),
          findsOneWidget);
      expect(find.byTooltip('仅本机，不同步'), findsOneWidget);

      // 放一首进去（空歌单的详情页只有空状态、没有头部），再点进去。
      final items = (await LibraryRepository(f.core).queryTracks()).items;
      await playlists.addItems(created.id, [items.first.id]);
      await tester.tap(row);
      await settle(tester);
      expect(find.textContaining('仅本机 · 1 首'), findsOneWidget);
      expect(find.byIcon(Icons.phonelink_lock_outlined), findsNWidgets(2));

      // 菜单「开始同步」→ 核心换 id → 壳跟着换，还停在这个歌单，小锁没了。
      await tester.tap(find.byTooltip('歌单操作'));
      await settle(tester);
      await tester.tap(find.text('开始同步'));
      await settle(tester);
      final synced =
          (await playlists.list()).singleWhere((p) => p.name == '秘密');
      expect(synced.localOnly, isFalse);
      expect(synced.id, isNot(created.id));
      expect(find.byType(PlaylistDetailPage), findsOneWidget);
      expect(find.textContaining('仅本机 · '), findsNothing);
      expect(find.byIcon(Icons.phonelink_lock_outlined), findsNothing);
      expect(tester.widget<YxSidebar>(sidebar).selectedPlaylistId, synced.id);
      expect(tester.takeException(), isNull);

      await f.finishInBody();
    });

    testWidgets('播放过的歌进最近播放，同曲折叠，清空后回空状态', (tester) async {
      final f = await scannedFixture(tester);
      await pumpWideShell(tester, f);

      // 记三条播放历史：同一首两遍 + 另一首一遍。playedAt 手工指定
      // （history.record 允许前端覆盖），保证顺序确定、不受秒级抖动影响。
      final playback = PlaybackRepository(f.core);
      final page = await LibraryRepository(f.core).queryTracks();
      expect(page.items.length, 2);
      final first = page.items[0];
      final second = page.items[1];
      await playback.recordPlay(first.id, playedAt: 1000);
      await playback.recordPlay(second.id, playedAt: 2000);
      await playback.recordPlay(first.id, playedAt: 3000);

      // rail 进「最近播放」：两行（同曲折叠，不是三条）。
      await tester.tap(find.text('最近播放'));
      await settle(tester);
      expect(find.text('还没有播放记录'), findsNothing);
      // 行是共用的曲目表那一行（track_table.dart）。
      expect(find.byType(TrackRow), findsNWidgets(2));
      // 最近一次是 first（playedAt 3000），折叠后它仍排在最前。
      expect(find.text(first.title), findsOneWidget);
      final firstTop = tester.getTopLeft(find.text(first.title)).dy;
      final secondTop = tester.getTopLeft(find.text(second.title)).dy;
      expect(firstTop, lessThan(secondTop));

      // 清空：确认对话框 → 回空状态（history.clear + invalidate 链路）。
      await tester.tap(find.text('清空最近播放'));
      await settle(tester);
      await tester.tap(find.text('清空'));
      await settle(tester);
      expect(find.text('还没有播放记录'), findsOneWidget);

      await f.finishInBody();
    });

    testWidgets('歌单头和「我喜欢的」的头是头几首封面的拼图（真核心、真的封面文件）', (tester) async {
      // 封面文件要真的读出来、解码：整条用例跑在真事件循环上。
      await tester.runAsync(() async {
        final f = await CoreFixture.open(registerTeardown: false);
        final sep = Platform.pathSeparator;
        final music = f.sub('music');
        // 两首歌要属于不同的专辑才有各自的封面：没有标签的歌在核心里都算
        // 同一张（专辑名是空），会借到同一张。
        writeWavWithAlbum('$music${sep}A${sep}01.wav', 'Alpha');
        writeWavWithAlbum('$music${sep}B${sep}01.wav', 'Beta');
        File('$music${sep}A${sep}cover.png').writeAsBytesSync(kOnePixelPng);
        // 第二张封面要和第一张内容不同才算另一张（封面按内容算 id）。
        await writeColorPng(
            '$music${sep}B${sep}cover.png', const Color(0xFF3355AA));

        final repo = LibraryRepository(f.core);
        await repo.addRoot(music);
        await repo.startScan();
        await waitForScan(f.core);
        final items = (await repo.queryTracks()).items;
        expect(items, hasLength(2));
        expect(
          items.map((t) => t.album).toSet(),
          {'Alpha', 'Beta'},
          reason: '前提：两首歌的专辑标签要被核心读出来，否则它们共用一张封面',
        );
        expect(
          {for (final t in items) await repo.coverPath(t.id, px: 160)},
          hasLength(2),
          reason: '前提：两首歌各有一张封面',
        );
        final playlists = PlaylistRepository(f.core);
        final id = await playlists.create('夜跑');
        await playlists.addItems(id, [for (final t in items) t.id]);
        for (final t in items) {
          await playlists.setFavorite(t.id, true);
        }
        final playlist =
            (await playlists.list()).singleWhere((p) => p.id == id);

        tester.view.physicalSize = const Size(1280, 720);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        Future<void> pumpPage(Widget page) async {
          await tester.pumpWidget(ProviderScope(
            overrides: [
              coreClientProvider.overrideWithValue(f.core),
              ...fakePlayerOverrides(),
            ],
            child: MaterialApp(home: Scaffold(body: page)),
          ));
          // 歌单内容、封面路径都是异步查的：等拼图出来。
          final collage = find.byType(CoverCollage);
          for (var i = 0; i < 200 && collage.evaluate().isEmpty; i++) {
            await Future<void>.delayed(const Duration(milliseconds: 20));
            await tester.pump();
          }
          expect(collage, findsOneWidget);

          // 两格是两张不同的缩略图文件，左右各半。
          final tiles =
              find.descendant(of: collage, matching: find.byType(Image));
          expect(tiles, findsNWidgets(2));
          final paths = [
            for (final image in tester.widgetList<Image>(tiles))
              (image.image as FileImage).file.path,
          ];
          expect(paths.toSet(), hasLength(2));
          for (final path in paths) {
            expect(File(path).existsSync(), isTrue);
          }
          final box = tester.getRect(collage);
          expect(box.size, const Size(160, 160));
          expect(tester.getRect(tiles.at(0)),
              Rect.fromLTWH(box.left, box.top, 80, 160));
          expect(tester.getRect(tiles.at(1)),
              Rect.fromLTWH(box.left + 80, box.top, 80, 160));

          // 两张缩略图真的解码出来了（RawImage 手里有图，不是读不出文件时的
          // 占位色）。
          final raw =
              find.descendant(of: collage, matching: find.byType(RawImage));
          List<RawImage> images;
          for (var i = 0;; i++) {
            await tester.pump();
            images = tester.widgetList<RawImage>(raw).toList();
            if (images.length == 2 && images.every((r) => r.image != null)) {
              break;
            }
            expect(i, lessThan(200), reason: '缩略图没有解码出来');
            await Future<void>.delayed(const Duration(milliseconds: 20));
          }
        }

        await pumpPage(PlaylistDetailPage(playlist: playlist));
        await pumpPage(const FavoritesPage());

        await f.finishInBody();
      });
    });
  });
}

/// 给 [writeWav] 写出来的 WAV 加一个 ID3v2.3 标签，只写「专辑」那一帧（TALB）。
/// TagLib 认 WAV 里 `id3 ` 这一块。专辑名只用 ASCII。
void writeWavWithAlbum(String path, String album) {
  writeWav(path);
  final text = [0, ...album.codeUnits]; // 编字节（0 = Latin-1）+ 文本
  final frames = BytesBuilder()
    ..add('TALB'.codeUnits)
    ..add([0, 0, 0, text.length]) // 帧长（普通 32 位大端）
    ..add([0, 0]) // 帧标志
    ..add(text);
  final body = frames.takeBytes();
  final tag = BytesBuilder()
    ..add('ID3'.codeUnits)
    ..add([3, 0, 0]) // 版本 2.3、没有标志
    ..add([
      (body.length >> 21) & 0x7f,
      (body.length >> 14) & 0x7f,
      (body.length >> 7) & 0x7f,
      body.length & 0x7f,
    ]) // 标签长（syncsafe）
    ..add(body);
  final tagBytes = tag.takeBytes();
  final pad = tagBytes.length.isOdd ? 1 : 0;

  // writeWav 的布局固定：RIFF(4) + 长度(4) + WAVE(4) + fmt 块(8 + 16) + data。
  final wav = File(path).readAsBytesSync();
  const dataAt = 36;
  expect(String.fromCharCodes(wav.sublist(36, 40)), 'data');
  final out = BytesBuilder()
    ..add(wav.sublist(0, dataAt))
    ..add('id3 '.codeUnits)
    ..add(_le32(tagBytes.length))
    ..add(tagBytes)
    ..add(List.filled(pad, 0))
    ..add(wav.sublist(dataAt));
  final bytes = out.takeBytes();
  ByteData.sublistView(bytes)
      .setUint32(4, bytes.length - 8, Endian.little); // RIFF 块长 = 文件长 - 8
  File(path).writeAsBytesSync(bytes);
}

Uint8List _le32(int value) =>
    (ByteData(4)..setUint32(0, value, Endian.little)).buffer.asUint8List();

/// 画一块纯色图存成 PNG。
Future<void> writeColorPng(String path, Color color) async {
  final recorder = ui.PictureRecorder();
  Canvas(recorder).drawPaint(Paint()..color = color);
  final image = await recorder.endRecording().toImage(4, 4);
  final bytes = await image.toByteData(format: ui.ImageByteFormat.png);
  File(path)
    ..parent.createSync(recursive: true)
    ..writeAsBytesSync(bytes!.buffer.asUint8List());
}
