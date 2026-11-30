// §7.1 移动端导航（<900px）的 widget 用例：底部 4 Tab（发现/音乐库/
// 播放列表/我的）、音乐库 chips 切子分区、「我的」push 二级页、MiniPlayer
// 常驻。
//
// 和 songs_page_test 同一立场（§10.2 的「不做 fake」对 UI 层同样成立）：
// 对真的 libyinxia_core.dll 跑——默认 Tab 就要建 SongsPage，绕不开核心。
// 没构建过核心的机器上整组跳过。FakeAsync 收尾坑同 songs_page_test 的
// 文件头注（teardown 不泵微任务 → fixture 不挂 addTearDown，body 里收）。
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'package:yinxia/features/library/providers.dart';
import 'package:yinxia/ui/app_shell.dart';
import 'package:yinxia/ui/discover/discover_page.dart';
import 'package:yinxia/ui/library/albums_page.dart';
import 'package:yinxia/ui/library/artists_page.dart';
import 'package:yinxia/ui/library/songs_page.dart';
import 'package:yinxia/ui/playback/player_bar.dart';
import 'package:yinxia/ui/playlist/playlists_page.dart';
import 'package:yinxia/ui/settings/settings_page.dart';

import '../core_test_util.dart';
import '../fake_player.dart';

void main() {
  group('AppShell 移动端导航', skip: coreLibraryAvailable ? null : kNoCoreLibraryReason, () {
    Future<void> pumpShell(WidgetTester tester, CoreFixture f) async {
      // 不设 physicalSize：默认 800×600，窄屏分支（§7.1 的 <900px）。
      await tester.pumpWidget(ProviderScope(
        overrides: [
          coreClientProvider.overrideWithValue(f.core),
          ...fakePlayerOverrides(),
        ],
        child: const MaterialApp(home: AppShell()),
      ));
      // 不用无参 pumpAndSettle：默认超时 10 分钟。200ms 步进、1 秒墙钟
      // 上限，足够所有微任务级联跑完。
      await tester.pumpAndSettle(
        const Duration(milliseconds: 200),
        EnginePhase.sendSemanticsUpdate,
        const Duration(seconds: 1),
      );
    }

    testWidgets('窄屏四 Tab，默认落音乐库（歌曲），MiniPlayer 常驻',
        (tester) async {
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
  });
}
