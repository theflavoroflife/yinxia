// 歌单详情页的「随身携带」开关（L2 文件同步，requirements §8.4）：没配服务器时
// 不出按钮；配了点一下写进 config 并跑一轮 L2 规划，再点取消。L2Sync 换成假
// 子类（规划逻辑在 test/features/sync/l2_sync_test.dart 对着真核心验）。
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:yinxia/config/app_config.dart';
import 'package:yinxia/core/ffi/core_client.dart';
import 'package:yinxia/core/models/playlist.dart';
import 'package:yinxia/features/downloads/data/download_repository.dart';
import 'package:yinxia/features/library/data/library_repository.dart';
import 'package:yinxia/features/library/providers.dart' show coreClientProvider;
import 'package:yinxia/features/playlist/data/playlist_repository.dart';
import 'package:yinxia/features/sync/data/sync_server.dart';
import 'package:yinxia/features/sync/l2_sync.dart';
import 'package:yinxia/features/sync/providers.dart';
import 'package:yinxia/ui/playlist/playlist_detail_page.dart';

import '../core_test_util.dart';
import '../fake_player.dart';

class _FakeL2 extends L2Sync {
  _FakeL2(AppConfig config)
      : super(_NoServer(), _NoRepo(), _NoLibrary(), _NoPlaylists(), config);

  int plans = 0;

  @override
  Future<L2Report> plan({bool isMetered = false}) async {
    plans++;
    return const L2Report(
        wanted: 3,
        alreadyLocal: 1,
        queued: 1,
        alreadyQueued: 0,
        notOnServer: 0,
        deferredMetered: 0);
  }
}

class _NoCore implements CoreClient {
  @override
  dynamic noSuchMethod(Invocation invocation) => throw UnimplementedError();
}

class _NoServer implements SyncServer {
  @override
  dynamic noSuchMethod(Invocation invocation) => throw UnimplementedError();
}

class _NoRepo extends DownloadRepository {
  _NoRepo() : super(_NoCore());
  @override
  dynamic noSuchMethod(Invocation invocation) => throw UnimplementedError();
}

class _NoLibrary extends LibraryRepository {
  _NoLibrary() : super(_NoCore());
  @override
  dynamic noSuchMethod(Invocation invocation) => throw UnimplementedError();
}

class _NoPlaylists extends PlaylistRepository {
  _NoPlaylists() : super(_NoCore());
  @override
  dynamic noSuchMethod(Invocation invocation) => throw UnimplementedError();
}

void main() {
  group('随身携带开关', skip: coreLibraryAvailable ? null : kNoCoreLibraryReason, () {
    Future<({CoreFixture f, Playlist playlist})> open(
        WidgetTester tester) async {
      final f = await CoreFixture.open(registerTeardown: false);
      final repo = PlaylistRepository(f.core);
      await repo.create('Road');
      final lists = await repo.list();
      addTearDown(() => f.finishInBody());
      return (f: f, playlist: lists.single);
    }

    Future<void> pumpPage(WidgetTester tester, CoreFixture f, Playlist playlist,
        {L2Sync? l2}) async {
      final config = AppConfig.forTesting();
      final player = FakePlayer();
      await tester.pumpWidget(ProviderScope(
        overrides: [
          coreClientProvider.overrideWithValue(f.core),
          ...player.overridesWith(config),
          if (l2 != null) l2SyncProvider.overrideWithValue(l2),
        ],
        child: MaterialApp(home: PlaylistDetailPage(playlist: playlist)),
      ));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
    }

    testWidgets('没配同步服务器：没有按钮', (tester) async {
      final (f: f, playlist: p) = await open(tester);
      await pumpPage(tester, f, p);
      expect(_carryButton(false), findsNothing);
      await f.finishInBody();
    });

    testWidgets('配了：点一下标记并规划一轮，再点取消', (tester) async {
      final (f: f, playlist: p) = await open(tester);
      final config = AppConfig.forTesting();
      final l2 = _FakeL2(config);
      final player = FakePlayer();
      await tester.pumpWidget(ProviderScope(
        overrides: [
          coreClientProvider.overrideWithValue(f.core),
          ...player.overridesWith(config),
          l2SyncProvider.overrideWithValue(l2),
        ],
        child: MaterialApp(home: PlaylistDetailPage(playlist: p)),
      ));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      expect(_carryButton(false), findsOneWidget);

      await tester.tap(_carryButton(false));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      expect(l2.plans, 1);
      expect(config.syncCarryPlaylists, [p.id]);
      expect(_carryButton(true), findsOneWidget);
      expect(find.textContaining('随身携带 3 首'), findsOneWidget);

      await tester.tap(_carryButton(true));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      expect(config.syncCarryPlaylists, isEmpty);
      expect(_carryButton(false), findsOneWidget);
      await f.finishInBody();
    });
  });
}

/// AppBar 里的随身携带按钮：按 tooltip 文案找（ material_ui 的 IconButton 在
/// AppBar 里不一定包 Tooltip，find.byTooltip 摸不到）。
Finder _carryButton(bool carried) => find.byWidgetPredicate((w) =>
    w is IconButton && w.tooltip == (carried ? '取消随身携带' : '随身携带（从同步服务器拉到本机）'));
