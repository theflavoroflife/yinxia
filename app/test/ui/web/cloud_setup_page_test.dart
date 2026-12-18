import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:yinxia/config/app_config.dart';
import 'package:yinxia/config/providers.dart';
import 'package:yinxia/features/settings/providers.dart';
import 'package:yinxia/ui/settings/web_settings_page.dart';
import 'package:yinxia/ui/theme/theme.dart';
import 'package:yinxia/ui/web/cloud_setup_page.dart';

import '../../fake_player.dart';

Widget _wrap(Widget child) => MaterialApp(
      theme: buildYxLightTheme(),
      home: child,
    );

void main() {
  testWidgets('CloudSetupPage 走完填写 Client ID → 登录 → 输入口令解锁', (tester) async {
    String? gotClientId;
    String? gotPass;
    bool? gotRemember;

    await tester.pumpWidget(_wrap(CloudSetupPage(
      initialClientId: '',
      clientIdFromBuild: false,
      onSignIn: (cid) async {
        gotClientId = cid;
        return const CloudSignInResult(libraryFound: true);
      },
      onUnlock: (pass, remember) async {
        gotPass = pass;
        gotRemember = remember;
        if (pass != 'ok-pass') return '同步口令不对，请重试';
        return null;
      },
    )));

    await tester.enterText(
        find.byType(TextField).first, '123.apps.googleusercontent.com');
    await tester.tap(find.text('登录 Google Drive'));
    await tester.pumpAndSettle();
    expect(gotClientId, '123.apps.googleusercontent.com');
    expect(find.text('解锁并进入音匣'), findsOneWidget);

    await tester.enterText(find.byType(TextField).first, 'wrong');
    await tester.tap(find.text('解锁并进入音匣'));
    await tester.pumpAndSettle();
    expect(find.text('同步口令不对，请重试'), findsOneWidget);

    await tester.enterText(find.byType(TextField).first, 'ok-pass');
    await tester.tap(find.text('解锁并进入音匣'));
    await tester.pump();
    expect(gotPass, 'ok-pass');
    expect(gotRemember, isTrue);
  });

  testWidgets('CloudSetupPage 检测到没有同步库时给出引导文案', (tester) async {
    await tester.pumpWidget(_wrap(CloudSetupPage(
      initialClientId: 'built-id.apps.googleusercontent.com',
      clientIdFromBuild: true,
      onSignIn: (_) async => const CloudSignInResult(libraryFound: false),
      onUnlock: (_, __) async => null,
    )));

    await tester.tap(find.text('登录 Google Drive'));
    await tester.pumpAndSettle();
    expect(find.textContaining('Google Drive 里还没有音匣同步库'), findsOneWidget);
  });

  testWidgets('CloudSetupPage 配置 Worker 地址后走 Worker 登录（免填 Client ID）',
      (tester) async {
    String? gotWorker;
    await tester.pumpWidget(_wrap(CloudSetupPage(
      initialClientId: '',
      clientIdFromBuild: false,
      onSignIn: (_) async => const CloudSignInResult(libraryFound: true),
      onSignInWithWorker: (url) async => gotWorker = url,
      onUnlock: (_, __) async => null,
    )));

    await tester.enterText(
      find.byType(TextField).last,
      'https://yinxia-oauth.foo.workers.dev/',
    );
    await tester.pump();
    expect(find.text('登录 Google Drive（自动续期）'), findsOneWidget);

    await tester.tap(find.text('登录 Google Drive（自动续期）'));
    await tester.pump();
    expect(gotWorker, 'https://yinxia-oauth.foo.workers.dev');
  });

  testWidgets('CloudSetupPage 从 Worker 回调回来（initialSignedIn）直接显示口令解锁',
      (tester) async {
    await tester.pumpWidget(_wrap(CloudSetupPage(
      initialClientId: '',
      clientIdFromBuild: false,
      initialWorkerUrl: 'https://yinxia-oauth.foo.workers.dev',
      workerUrlFromBuild: true,
      initialSignedIn: true,
      onSignIn: (_) async => const CloudSignInResult(libraryFound: true),
      onUnlock: (_, __) async => null,
    )));

    expect(find.text('解锁并进入音匣'), findsOneWidget);
  });

  testWidgets('WebSettingsPage 在云端模式下显示「立即同步」与「退出 Google Drive…」',
      (tester) async {
    var synced = false;
    await tester.pumpWidget(ProviderScope(
      overrides: [
        ...fakePlayerOverrides(),
        themeModeProvider.overrideWith((_) => AppThemeMode.light),
        appInfoProvider.overrideWith((_) async => {
              'name': '音匣云端（Google Drive）',
              'abiVersion': 'cloud-web-1',
            }),
        webCloudSyncNowProvider.overrideWithValue(() async {
          synced = true;
        }),
        unpairProvider.overrideWithValue(() async {}),
      ],
      child: _wrap(const Scaffold(body: SettingsPage())),
    ));
    await tester.pumpAndSettle();

    expect(find.text('已直连 Google Drive 曲库（无后台服务器）'), findsOneWidget);
    expect(find.text('立即同步'), findsOneWidget);
    expect(find.text('退出 Google Drive…'), findsOneWidget);

    await tester.ensureVisible(find.text('立即同步'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('立即同步'));
    await tester.pumpAndSettle();
    expect(synced, isTrue);
    expect(find.text('已与 Google Drive 完成同步'), findsOneWidget);
  });
}
