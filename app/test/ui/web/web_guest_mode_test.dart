import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:yinxia/config/app_config.dart';
import 'package:yinxia/config/providers.dart';
import 'package:yinxia/core/core_client.dart';
import 'package:yinxia/core/ffi/core_methods.dart';
import 'package:yinxia/features/library/providers.dart' show coreClientProvider;
import 'package:yinxia/features/webcloud/web_cloud_session.dart';
import 'package:yinxia/ui/library/songs_page.dart';
import 'package:yinxia/ui/settings/web_settings_page.dart';
import 'package:yinxia/ui/theme/theme.dart';
import 'package:yinxia/ui/web/cloud_setup_page.dart' show CloudSignInResult;
import 'package:yinxia/ui/web/cloud_sign_in_dialog.dart';
import 'package:yinxia/ui/web/web_cloud_controls.dart';

class _EmptyWebCoreClient implements CoreClient {
  @override
  Stream<CoreEvent> get events => const Stream.empty();

  @override
  Future<Map<String, dynamic>> call(
    String method, [
    Map<String, dynamic> args = const {},
  ]) async =>
      switch (method) {
        CoreMethods.appInfo => {
            'name': '音匣网页端（本地 / 离线缓存）',
            'abiVersion': 'cloud-web-1',
          },
        CoreMethods.libraryRoots => {'items': <Object>[]},
        CoreMethods.libraryStats => {
            'tracks': 0,
            'albums': 0,
            'artists': 0,
            'durationMs': 0,
            'totalSize': 0,
          },
        CoreMethods.libraryTracksQuery => {'items': <Object>[], 'total': 0},
        _ => <String, dynamic>{},
      };

  @override
  Future<void> dispose({
    Duration scanDrainTimeout = const Duration(seconds: 5),
  }) async {}
}

Widget _wrap(Widget child, List<Override> overrides) {
  return ProviderScope(
    overrides: [
      coreClientProvider.overrideWithValue(_EmptyWebCoreClient()),
      appConfigProvider.overrideWithValue(AppConfig.forTesting()),
      themeModeProvider.overrideWith((_) => AppThemeMode.light),
      ...overrides,
    ],
    child: MaterialApp(
      theme: buildYxLightTheme(),
      home: Scaffold(body: child),
    ),
  );
}

void main() {
  testWidgets('免登录网页模式：空曲库显示登录与打开本地音乐按钮', (tester) async {
    var folderPicked = 0;
    var filesPicked = 0;
    var signInOpened = 0;
    final actions = WebCloudActions(
      openSignInDialog: (_, {String? reason}) async {
        signInOpened++;
        return false;
      },
      pickLocalFolder: () async {
        folderPicked++;
        return 3;
      },
      pickLocalFiles: () async {
        filesPicked++;
        return 2;
      },
      clearLocalTracks: () async {},
      syncNow: (_) async {},
      signOut: () async {},
    );

    await tester.pumpWidget(_wrap(
      const SongsPage(),
      [webCloudActionsProvider.overrideWithValue(actions)],
    ));
    await tester.pumpAndSettle();

    expect(find.text('先听本机音乐，或连接 Google Drive'), findsOneWidget);
    expect(find.text('登录 Google Drive'), findsOneWidget);
    expect(find.text('打开本地文件夹'), findsOneWidget);
    expect(find.text('选择音频文件'), findsOneWidget);

    await tester.tap(find.text('打开本地文件夹'));
    await tester.pumpAndSettle();
    expect(folderPicked, 1);
    expect(find.text('已导入 3 首本地音乐'), findsOneWidget);

    await tester.tap(find.text('选择音频文件'));
    await tester.pumpAndSettle();
    expect(filesPicked, 1);

    await tester.tap(find.text('登录 Google Drive'));
    await tester.pump();
    expect(signInOpened, 1);
  });

  testWidgets('顶栏胶囊与设置页在未登录 / 已连接状态下正确切换', (tester) async {
    tester.view.physicalSize = const Size(1000, 1400);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    final controller = WebCloudSessionController(
      const WebCloudSessionState(
        status: WebCloudStatus.signedOut,
        localTrackCount: 4,
      ),
    );
    final actions = WebCloudActions(
      openSignInDialog: (_, {String? reason}) async => false,
      pickLocalFolder: () async => 0,
      pickLocalFiles: () async => 0,
      clearLocalTracks: () async {
        controller.update((s) => s.copyWith(localTrackCount: 0));
      },
      syncNow: (_) async {},
      signOut: () async {
        controller.update((s) => s.copyWith(status: WebCloudStatus.signedOut));
      },
    );

    await tester.pumpWidget(_wrap(
      const Column(
        children: [
          WebCloudTopBarControls(),
          Expanded(child: SettingsPage()),
        ],
      ),
      [
        webCloudSessionProvider.overrideWith((_) => controller),
        webCloudActionsProvider.overrideWithValue(actions),
      ],
    ));
    await tester.pumpAndSettle();

    expect(find.text('本地音乐 (4)'), findsOneWidget);
    expect(find.text('登录云盘'), findsOneWidget);
    expect(find.text('本机音乐（免登录）'), findsOneWidget);
    expect(find.text('Google Drive 云端曲库'), findsOneWidget);
    expect(find.text('本次已导入 4 首本机音频'), findsOneWidget);

    controller.update((s) => s.copyWith(status: WebCloudStatus.connected));
    await tester.pumpAndSettle();

    expect(find.text('Google Drive'), findsOneWidget);
    expect(find.text('立即同步'), findsOneWidget);
    expect(find.text('退出 Google Drive…'), findsOneWidget);
  });

  testWidgets('按需登录弹窗支持登录并输入同步口令解锁', (tester) async {
    bool? dialogResult;
    String? unlockedWith;

    await tester.pumpWidget(MaterialApp(
      theme: buildYxLightTheme(),
      home: Builder(
        builder: (context) => Scaffold(
          body: FilledButton(
            onPressed: () async {
              dialogResult = await showCloudSignInDialog(
                context,
                initialClientId: 'cid-123',
                clientIdFromBuild: true,
                reason: '播放 Google Drive 云端曲目需要先登录。',
                onSignIn: (_) async => const CloudSignInResult(
                  libraryFound: true,
                  autoUnlocked: false,
                ),
                onUnlock: (pass, remember) async {
                  unlockedWith = pass;
                  return null;
                },
              );
            },
            child: const Text('打开弹窗'),
          ),
        ),
      ),
    ));

    await tester.tap(find.text('打开弹窗'));
    await tester.pumpAndSettle();
    expect(find.text('播放 Google Drive 云端曲目需要先登录。'), findsOneWidget);

    await tester.tap(find.text('登录 Google Drive').last);
    await tester.pumpAndSettle();
    expect(find.text('输入同步口令'), findsOneWidget);

    await tester.enterText(find.byType(TextField), 'my-secret');
    await tester.tap(find.text('解锁并同步'));
    await tester.pumpAndSettle();

    expect(unlockedWith, 'my-secret');
    expect(dialogResult, isTrue);
  });

  testWidgets('按需登录弹窗：Worker 探活不可达时自动无缝降级到 GIS 直连登录', (tester) async {
    bool? dialogResult;
    String? triedWorker;
    String? fallbackClientId;

    await tester.pumpWidget(MaterialApp(
      theme: buildYxLightTheme(),
      home: Builder(
        builder: (context) => Scaffold(
          body: FilledButton(
            onPressed: () async {
              dialogResult = await showCloudSignInDialog(
                context,
                initialClientId: 'cid-fallback',
                clientIdFromBuild: true,
                initialWorkerUrl: 'https://yinxia-oauth.example.workers.dev',
                workerUrlFromBuild: true,
                onSignInWithWorker: (workerUrl) async {
                  triedWorker = workerUrl;
                  return false; // 模拟公司网络无法连通 Worker
                },
                onSignIn: (cid) async {
                  fallbackClientId = cid;
                  return const CloudSignInResult(
                    libraryFound: true,
                    autoUnlocked: true,
                  );
                },
                onUnlock: (_, __) async => null,
              );
            },
            child: const Text('打开弹窗'),
          ),
        ),
      ),
    ));

    await tester.tap(find.text('打开弹窗'));
    await tester.pumpAndSettle();

    await tester.tap(find.text('登录（自动续期）'));
    await tester.pumpAndSettle();

    expect(triedWorker, 'https://yinxia-oauth.example.workers.dev');
    expect(fallbackClientId, 'cid-fallback');
    expect(dialogResult, isTrue);
  });

  testWidgets('设置页「音频本地缓存」卡支持切换档位与清空缓存', (tester) async {
    tester.view.physicalSize = const Size(1000, 1400);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    int? changedLimit;
    var cleared = 0;
    final controller = WebCloudSessionController(
      const WebCloudSessionState(
        status: WebCloudStatus.signedOut,
        audioCacheLimitBytes: 2 * 1024 * 1024 * 1024,
        cachedAudioCount: 3,
        cachedAudioBytes: 45 * 1024 * 1024,
        browserQuotaBytes: 20 * 1024 * 1024 * 1024,
      ),
    );
    final actions = WebCloudActions(
      openSignInDialog: (_, {String? reason}) async => false,
      pickLocalFolder: () async => 0,
      pickLocalFiles: () async => 0,
      clearLocalTracks: () async {},
      syncNow: (_) async {},
      signOut: () async {},
      setAudioCacheLimit: (limit) async {
        changedLimit = limit;
        controller.update((s) => s.copyWith(audioCacheLimitBytes: limit));
      },
      clearAudioCache: () async {
        cleared++;
        controller.update(
          (s) => s.copyWith(cachedAudioCount: 0, cachedAudioBytes: 0),
        );
      },
    );

    await tester.pumpWidget(_wrap(
      const SettingsPage(),
      [
        webCloudSessionProvider.overrideWith((_) => controller),
        webCloudActionsProvider.overrideWithValue(actions),
      ],
    ));
    await tester.pumpAndSettle();

    expect(find.text('音频本地缓存'), findsOneWidget);
    expect(find.textContaining('已缓存 3 首'), findsOneWidget);
    expect(find.text('4 GB'), findsOneWidget);

    await tester.tap(find.text('4 GB'));
    await tester.pumpAndSettle();
    expect(changedLimit, 4 * 1024 * 1024 * 1024);

    await tester.tap(find.text('清空音频缓存'));
    await tester.pumpAndSettle();
    expect(cleared, 1);
    expect(find.textContaining('已缓存 0 首'), findsOneWidget);
  });
}
