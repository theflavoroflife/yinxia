// design.md §19.15：音乐源在桌面设置内容区打开，保留窗口外壳。
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:yinxia/core/ffi/core_methods.dart';
import 'package:yinxia/features/library/providers.dart';
import 'package:yinxia/ui/app_shell.dart';
import 'package:yinxia/ui/playback/player_bar.dart';
import 'package:yinxia/ui/settings/sources_page.dart';
import 'package:yinxia/ui/shell/sidebar.dart';
import 'package:yinxia/ui/shell/top_bar.dart';

import '../core_test_util.dart';
import '../fake_player.dart';

void main() {
  testWidgets('音乐源只替换设置内容区，并用目录名称显示远程根', (tester) async {
    tester.view.physicalSize = const Size(1280, 720);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final fixture = await CoreFixture.open(registerTeardown: false);
    const albumRoot = 'gdrive://folder/music-id';
    final account = await fixture.core.call(CoreMethods.accountUpsert, {
      'kind': 'gdrive',
      'identity': 'music@example.com',
      'displayName': '音乐账号',
    });
    await fixture.core.call(CoreMethods.libraryAddRoot, {
      'kind': 'gdrive',
      'accountId': account['id'],
      'path': albumRoot,
      'locator': 'music-id',
      'displayName': 'music',
    });
    await tester.pumpWidget(ProviderScope(
      overrides: [
        coreClientProvider.overrideWithValue(fixture.core),
        ...fakePlayerOverrides(),
      ],
      child: const MaterialApp(home: AppShell()),
    ));
    await tester.pumpAndSettle();
    final settings =
        find.descendant(of: find.byType(YxSidebar), matching: find.text('设置'));
    final player = find.byType(PlayerBar).evaluate().single;
    final topBar = find.byType(YxTopBar).evaluate().single;
    await tester.tap(settings);
    await tester.pumpAndSettle();
    expect(find.text(albumRoot), findsNothing);

    await tester.tap(find.text('音乐源'));
    await tester.pumpAndSettle();
    expect(find.byType(SourcesPage), findsOneWidget);
    expect(find.byType(PlayerBar).evaluate().single, same(player));
    expect(find.byType(YxTopBar).evaluate().single, same(topBar));
    expect(settings, findsOneWidget);
    expect(find.text('存储账号'), findsOneWidget);
    expect(find.text('远程文件夹'), findsOneWidget);
    expect(find.text('music'), findsOneWidget);
    expect(find.text(albumRoot), findsNothing);
    expect(find.text('添加文件夹'), findsOneWidget);

    await tester.tap(find.byTooltip('返回设置'));
    await tester.pumpAndSettle();
    expect(find.byType(SourcesPage), findsNothing);
    expect(find.text('音乐源'), findsOneWidget);
    await fixture.finishInBody();
  }, skip: !coreLibraryAvailable);
}
