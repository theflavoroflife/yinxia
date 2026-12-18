// 设置页（§7.2）M5 收尾新增的几张卡：在线曲源 clientId、音质档位、
// 转码 ffmpeg 路径、启动扫描开关。对着**真的** AppConfig（systemTemp 落
// 盘）断言「改了 → config.json 里真的有」。
//
// 不加载 DLL：SettingsPage 只 watch FutureProvider（roots / stats /
// app.info），没有 coreClientProvider override 时它们进错误态——
// AsyncSectionView 有错误视图，页面照常 build，不影响这些卡的断言。
// 曲库目录/关于两块是 M2 既有行为，数据层早有覆盖，这里不重测。
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import '../fake_player.dart';
import '../fake_desktop_host.dart';
import '../features/sources/fake_storage_provider.dart';

import 'package:yinxia/config/providers.dart';
import 'package:yinxia/config/app_config.dart';
import 'package:yinxia/config/app_config_file.dart';
import 'package:yinxia/core/core_client.dart';
import 'package:yinxia/core/models/download.dart' show DownloadSettings;
import 'package:yinxia/features/backup/backup_repository.dart';
import 'package:yinxia/features/backup/providers.dart';
import 'package:yinxia/features/downloads/providers.dart'
    show downloadSettingsProvider;
import 'package:yinxia/core/models/sync.dart';
import 'package:yinxia/features/settings/providers.dart';
import 'package:yinxia/features/sources/offline_cache.dart';
import 'package:yinxia/features/sources/remote_scan_scheduler.dart';
import 'package:yinxia/features/sources/remote_scan_scheduler_provider.dart'
    show remoteScanSchedulerProvider;
import 'package:yinxia/features/library/data/library_repository.dart';
import 'package:yinxia/features/library/folder_watcher.dart';
import 'package:yinxia/core/models/library.dart';
import 'package:yinxia/features/library/providers.dart';
import 'package:yinxia/features/transcode/data/mflac_converter.dart';
import 'package:yinxia/features/transcode/providers.dart';
import 'package:yinxia/platform/desktop_host.dart';
import 'package:yinxia/playback/player_service.dart' show kMaxCrossfadeSeconds;
import 'package:yinxia/ui/settings/settings_page.dart';
import 'package:yinxia/ui/settings/sync_settings_card.dart';
import 'package:yinxia/ui/settings/sync_wizard.dart';
import 'package:yinxia/features/sync/data/mailbox_repository.dart';
import 'package:yinxia/features/sync/data/sync_repository.dart';
import 'package:yinxia/features/sync/data/sync_server.dart';
import 'package:yinxia/features/sync/data/mailbox_key_store.dart';
import 'package:yinxia/features/sync/mailbox_cleanup.dart';
import 'package:yinxia/features/sync/mailbox_engine.dart';
import 'package:yinxia/features/sync/mailbox_locations.dart';
import 'package:yinxia/features/sync/mailbox_setup.dart';
import 'package:yinxia/features/sync/providers.dart';
import 'package:yinxia/features/sync/sync_engine.dart';
import 'package:yinxia/features/sync/mdns_discovery.dart';

void main() {
  late Directory dir;
  late AppConfig config;

  setUp(() async {
    dir = Directory.systemTemp.createTempSync('yinxia_settings_test_');
    config = await loadAppConfig(dir.path);
  });

  tearDown(() {
    try {
      dir.deleteSync(recursive: true);
    } on FileSystemException {
      // Windows 句柄偶尔没松开，systemTemp 自己会清。
    }
  });

  /// 每次 pump 的那个假播放器：播放卡的用例要拿它的后端看「设置有没有打过去」。
  late FakePlayer player;

  Future<void> pumpPage(WidgetTester tester,
      {List<Override> overrides = const [],
      Future<List<DiscoveredServer>> Function()? discover,
      Override? watcherOverride}) async {
    // 800×2400 的竖长视口：整页 ListView 全量建行、全部可见——几张卡
    // 在默认 600px 视口里都在折叠线下，先滚后点容易点到滚走的目标上。
    // 在默认 600px 视口里都在折叠线下，先滚后点容易点到滚走的目标上。
    tester.view.physicalSize = const Size(800, 5000);
    tester.view.devicePixelRatio = 1.0;
    // 「播放」卡要读 playerServiceProvider（启动时按 config 打一遍无缝 /
    // 均衡器）：用假播放器，顺带把真文件 AppConfig 挂上。
    player = FakePlayer();
    // 同步卡没配对时会在首帧后找一轮 mDNS（真套接字 + 真时钟，FakeAsync 里
    // 等不到）：默认换成「什么都没找到」，要列表的用例自己给。
    await tester.pumpWidget(ProviderScope(
      overrides: [
        ...player.overridesWith(config),
        syncDiscoveryProvider
            .overrideWithValue(discover ?? () async => const []),
        // 监视文件夹：默认不建（会去拿核心），要它的用例自己给 override。
        watcherOverride ?? folderWatcherProvider.overrideWithValue(null),
        ...overrides
      ],
      child: const MaterialApp(home: Scaffold(body: SettingsPage())),
    ));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
  }

  /// 卡片定位：拿卡里独有的文案找到那张 Card，再在卡里找按钮——两处
  /// 「保存」（曲源/转码）长一个样。
  Finder saveButtonIn(Finder cardText) => find.descendant(
        of: find.ancestor(of: cardText, matching: find.byType(Card)),
        matching: find.widgetWithText(FilledButton, '保存'),
      );

  testWidgets('Windows 转码设置能打开 MFLAC 导入对话框', (tester) async {
    await pumpPage(tester,
        overrides: [bundledMflacToolsProvider.overrideWithValue(null)]);
    final entry = find.text('导入 MFLAC…');
    await tester.ensureVisible(entry);
    await tester.tap(entry);
    await tester.pumpAndSettle();

    expect(find.text('选择 um.exe'), findsOneWidget);
    expect(find.text('选择 qmpc-mmkv-cli.exe'), findsOneWidget);
    expect(find.text('选择源文件夹…'), findsOneWidget);
    final start = tester.widget<FilledButton>(
      find.widgetWithText(FilledButton, '转换为 FLAC'),
    );
    expect(start.onPressed, isNull);
  }, skip: !Platform.isWindows);

  testWidgets('Windows 发布包自带工具时，导入无需选择两个程序', (tester) async {
    final bundle = Directory('${dir.path}/mflac-tools')..createSync();
    File('${bundle.path}/um.exe').createSync();
    expect(MflacConverter.bundledTools(dir), isNull);
    File('${bundle.path}/qmpc-mmkv-cli.exe').createSync();
    final tools = MflacConverter.bundledTools(dir);
    expect(tools, isNotNull);
    await pumpPage(tester,
        overrides: [bundledMflacToolsProvider.overrideWithValue(tools)]);
    final entry = find.text('导入 MFLAC…');
    await tester.ensureVisible(entry);
    await tester.tap(entry);
    await tester.pumpAndSettle();

    expect(find.text('选择 um.exe'), findsNothing);
    expect(find.text('选择 qmpc-mmkv-cli.exe'), findsNothing);
    expect(find.text('选择歌曲…'), findsOneWidget);
    expect(find.text('选择输出文件夹…'), findsOneWidget);
  }, skip: !Platform.isWindows);

  testWidgets('恢复默认缓存目录时当前目录用到重启，下载目录保持原值', (tester) async {
    final parent = '${dir.path}/自选缓存';
    config.offlineCacheDir = parent;
    config.downloadDir = '${dir.path}/普通下载';
    await pumpPage(tester, overrides: [
      appInfoProvider.overrideWith((ref) async => {'dataDir': dir.path}),
    ]);
    final active = OfflineCache.customDirectory(parent);
    expect(find.textContaining(active), findsOneWidget);

    await tester.tap(find.widgetWithText(TextButton, '恢复默认'));
    await tester.pumpAndSettle();
    expect(find.textContaining(active), findsOneWidget);
    expect(
        find.textContaining('重启后使用 ${OfflineCache.legacyDirectory(dir.path)}'),
        findsOneWidget);
    final reloaded = await loadAppConfig(dir.path);
    expect(reloaded.offlineCacheDir, isEmpty);
    expect(reloaded.downloadDir, config.downloadDir);
  }, skip: !Platform.isWindows);

  for (final downloadFirst in [true, false]) {
    testWidgets(downloadFirst ? '先设置下载目录，缓存拒绝同一目录' : '先设置缓存目录，下载拒绝同一目录',
        (tester) async {
      final shared = '${dir.path}/Shared';
      Directory(shared).createSync();
      if (downloadFirst) {
        config.downloadDir = shared;
      } else {
        config.offlineCacheDir = shared;
      }
      await config.save();
      await pumpPage(tester, overrides: [
        settingsDirectoryPickerProvider.overrideWithValue(
          (_) async => '${dir.path}/SHARED/./',
        ),
      ]);
      final tile =
          find.widgetWithText(ListTile, downloadFirst ? '离线缓存目录' : '普通下载的存放位置');
      await tester.tap(find.descendant(
          of: tile, matching: find.widgetWithText(TextButton, '更改目录')));
      await tester.pumpAndSettle();

      expect(find.text('下载目录和离线缓存目录不能相同，请选择其他文件夹。'), findsOneWidget);
      final reloaded = await loadAppConfig(dir.path);
      expect(reloaded.downloadDir, downloadFirst ? shared : '');
      expect(reloaded.offlineCacheDir, downloadFirst ? '' : shared);
    }, skip: !Platform.isWindows);
  }

  testWidgets('默认缓存目录已被下载占用时不能恢复默认', (tester) async {
    final parent = '${dir.path}/自选缓存';
    config.offlineCacheDir = parent;
    config.downloadDir = OfflineCache.legacyDirectory(dir.path);
    await config.save();
    await pumpPage(tester, overrides: [
      appInfoProvider.overrideWith((ref) async => {'dataDir': dir.path}),
    ]);

    await tester.tap(find.widgetWithText(TextButton, '恢复默认'));
    await tester.pumpAndSettle();
    expect(find.text('下载目录和离线缓存目录不能相同，请选择其他文件夹。'), findsOneWidget);
    expect((await loadAppConfig(dir.path)).offlineCacheDir, parent);
  }, skip: !Platform.isWindows);

  group('音乐目录（FR-3.1 下载目录自动入库）', () {
    testWidgets('被自动登记的下载目录标出来、不给「移除目录」；别的目录照旧', (tester) async {
      final library = Directory('${dir.path}/Library')..createSync();
      final download = Directory('${dir.path}/Music/Yinxia')
        ..createSync(recursive: true);
      // 核心登记的是解析过符号链接、规整过的写法，设置页拿到的是配置里的
      // 原样（Android 上一个是 /data/data/…、一个是 /data/user/0/…）。这里用
      // 大小写和结尾分隔符造出同样的差别：比的是目录，不是字符串。
      final reported =
          Platform.isWindows ? download.path.toUpperCase() : download.path;
      await pumpPage(tester, overrides: [
        libraryRootsProvider.overrideWith((ref) async => [
              LibraryRoot(
                  id: 'r-library',
                  path: library.path,
                  enabled: true,
                  addedAt: 1,
                  trackCount: 12),
              LibraryRoot(
                  id: 'r-download',
                  path: reported,
                  enabled: true,
                  addedAt: 2,
                  trackCount: 3),
            ]),
        downloadSettingsProvider.overrideWith((ref) async =>
            DownloadSettings(dir: '${download.path}${Platform.pathSeparator}')),
      ]);

      expect(find.text('下载目录 · 3 首'), findsOneWidget);
      expect(find.text('12 首'), findsOneWidget);
      // 只有「Library」那一行有移除按钮：下载目录移掉了也会被核心再登记回来。
      expect(find.byTooltip('移除目录'), findsOneWidget);
    });

    testWidgets('移除目录的对话框按实际行为措辞：两个选项都说明本机会少歌，区别只在其他设备', (tester) async {
      final library = Directory('${dir.path}/Library')..createSync();
      final repo = _RecordingLibrary();
      await pumpPage(tester, overrides: [
        libraryRootsProvider.overrideWith((ref) async => [
              LibraryRoot(
                  id: 'r-library',
                  path: library.path,
                  enabled: true,
                  addedAt: 1,
                  trackCount: 12),
            ]),
        libraryRepositoryProvider.overrideWithValue(repo),
      ]);

      await tester.tap(find.byTooltip('移除目录'));
      await tester.pumpAndSettle();

      // 以前写的是「保留曲目：…已入库的歌还在」，而核心的 deleteTracks 只
      // 决定要不要同步给其他设备——两个选项都会让本机的这些歌消失。
      expect(find.textContaining('12 首歌会从这台设备的曲库里移除'), findsOneWidget);
      expect(find.textContaining('硬盘上的文件不会被删除'), findsOneWidget);
      expect(find.textContaining('已入库的歌还在'), findsNothing);
      expect(find.text('保留曲目'), findsNothing);

      await tester.tap(find.widgetWithText(TextButton, '仅本机移除'));
      await tester.pumpAndSettle();
      expect(repo.removed, [('r-library', false)]);

      await tester.tap(find.byTooltip('移除目录'));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(FilledButton, '所有设备移除'));
      await tester.pumpAndSettle();
      expect(repo.removed, [('r-library', false), ('r-library', true)]);

      // 取消不动库。
      await tester.tap(find.byTooltip('移除目录'));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(TextButton, '取消'));
      await tester.pumpAndSettle();
      expect(repo.removed, hasLength(2));
    });
  });

  testWidgets('在线曲源：填 clientId 保存进 config.json', (tester) async {
    await pumpPage(tester);

    await tester.enterText(
        find.widgetWithText(TextField, 'clientId'), 'abc-123');
    await tester.tap(saveButtonIn(find.text('Jamendo clientId')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));

    expect(config.jamendoClientId, 'abc-123');
    // 落盘也真的发生了：重新 load 读得回来。
    final reloaded = await loadAppConfig(dir.path);
    expect(reloaded.jamendoClientId, 'abc-123');
    expect(find.text('已保存。发现页可以用曲源了。'), findsOneWidget);
  });

  testWidgets('在线曲源：开关与优先级落盘（FR-2.7）', (tester) async {
    await pumpPage(tester);

    // 缺省 Jamendo 在前，第一行的上移按钮是灰的。
    final ups = find.widgetWithIcon(IconButton, Icons.arrow_upward);
    expect(tester.widget<IconButton>(ups.first).onPressed, isNull);

    await tester.tap(ups.last);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    expect(config.sourceOrder, ['archive', 'jamendo']);

    await tester.tap(find.widgetWithText(SwitchListTile, 'Internet Archive'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));

    final reloaded = await loadAppConfig(dir.path);
    expect(reloaded.sourceOrder, ['archive', 'jamendo']);
    expect(reloaded.sourceEnabled('archive'), isFalse);
    expect(reloaded.sourceEnabled('jamendo'), isTrue);
  });

  testWidgets('音质档位：默认优先无损，点紧凑写 compact', (tester) async {
    await pumpPage(tester);

    // 缺省 losslessFirst。
    expect(config.downloadQualityTier, 'losslessFirst');

    await tester.tap(find.text('紧凑'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));

    expect(config.downloadQualityTier, 'compact');
    final reloaded = await loadAppConfig(dir.path);
    expect(reloaded.downloadQualityTier, 'compact');
  });

  testWidgets('转码：填 ffmpeg 路径保存', (tester) async {
    await pumpPage(tester);

    await tester.enterText(find.widgetWithText(TextField, 'ffmpeg.exe 完整路径'),
        r'C:\tools\ffmpeg.exe');
    await tester.tap(saveButtonIn(find.text('ffmpeg 位置')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));

    expect(config.transcodeFfmpeg, r'C:\tools\ffmpeg.exe');
    final reloaded = await loadAppConfig(dir.path);
    expect(reloaded.transcodeFfmpeg, r'C:\tools\ffmpeg.exe');
  });

  testWidgets('启动扫描：默认开，关掉落盘', (tester) async {
    await pumpPage(tester);

    expect(config.scanOnStart, isTrue);

    // 按文案定位：桌面那张卡里也有一个 SwitchListTile（§7.6 托盘）。
    await tester.tap(find.widgetWithText(SwitchListTile, '启动时自动扫描'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));

    expect(config.scanOnStart, isFalse);
    final reloaded = await loadAppConfig(dir.path);
    expect(reloaded.scanOnStart, isFalse);
  });

  testWidgets('桌面：关窗缩到托盘默认开，关掉落盘（§7.6）', (tester) async {
    // 没有托盘可回来的平台上这张卡换成一句说明，开关不出现。
    if (!Platform.isWindows) {
      await pumpPage(tester);
      expect(find.text('当前平台没有系统托盘。'), findsOneWidget);
      return;
    }
    await pumpPage(tester);

    expect(config.closeToTray, isTrue);
    await tester.tap(find.widgetWithText(SwitchListTile, '关闭窗口时最小化到托盘'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));

    expect(config.closeToTray, isFalse);
    final reloaded = await loadAppConfig(dir.path);
    expect(reloaded.closeToTray, isFalse);
  });

  group('日志卡（M7 日志导出）', () {
    // 点「导出日志…」会开系统目录选择器（平台通道），testWidgets 里走
    // 不到那一步——搬运逻辑在 diagnostics_test 里按纯 IO 测，这里只测
    // 卡片的可用/禁用两个形态。
    Finder exportButton() => find.widgetWithText(OutlinedButton, '导出日志…');

    testWidgets('app.info 给出 dataDir 时可导出', (tester) async {
      await pumpPage(tester, overrides: [
        appInfoProvider.overrideWith((ref) async => {'dataDir': dir.path}),
      ]);
      await tester.pump(const Duration(milliseconds: 100));

      expect(find.text('运行日志与崩溃记录'), findsOneWidget);
      final button = tester.widget<OutlinedButton>(exportButton());
      expect(button.onPressed, isNotNull);
    });

    testWidgets('核心没起来（app.info 失败）时按钮禁用', (tester) async {
      await pumpPage(tester);

      final button = tester.widget<OutlinedButton>(exportButton());
      expect(button.onPressed, isNull);
    });
  });

  group('同步卡（P1，design.md §6.7 / §19.14）', () {
    // yinxiad 的配对 UI 收在「高级」里（§19.14），没配对时要先展开。
    Future<void> openAdvanced(WidgetTester tester) async {
      await tester.tap(find.text('高级（自建 yinxiad 服务器）'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 500));
    }

    // 配对走 syncServerFactoryProvider（换成假的，不连网）；「立即同步」走
    // syncEngineProvider（假引擎，回一份固定的账）。两边都只验卡片把它们
    // 串对了——合并逻辑在 sync_engine_test 里对着真核心测。
    testWidgets('填配对码 → 配对 → 显示已配对 → 立即同步报账', (tester) async {
      final fakeServer = _FakePairingServer();
      await pumpPage(tester, overrides: [
        syncServerFactoryProvider.overrideWithValue((_) => fakeServer),
        syncEngineProvider.overrideWithValue(_FakeEngine(config)),
      ]);
      await openAdvanced(tester);
      await tester.enterText(
          find.widgetWithText(TextField, '服务器地址（如 http://nas:8720）'),
          'http://nas:8720');
      await tester.enterText(find.widgetWithText(TextField, '配对码'), '123456');
      await tester.tap(find.widgetWithText(FilledButton, '配对'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      await tester.pump(const Duration(milliseconds: 100));

      expect(fakeServer.pairedWith, ('123456', '音匣'));
      final reloaded = await loadAppConfig(dir.path);
      expect(reloaded.syncServer, 'http://nas:8720');
      expect(reloaded.syncToken, 'tok-fake');
      expect(reloaded.syncMode, SyncMode.yinxiad, reason: '配对上了就按 yinxiad 走');
      expect(find.textContaining('已配对 · 上次同步'), findsOneWidget);
      expect(find.widgetWithText(FilledButton, '立即同步'), findsOneWidget);

      await tester.tap(find.widgetWithText(FilledButton, '立即同步'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      // 配对那条 SnackBar 还在，第二条排队：先让它播完（入场动画 + 4s 停留 +
      // 出场动画，每段都要单独推进时钟）。
      await tester.pump(const Duration(seconds: 5));
      await tester.pump(const Duration(seconds: 5));
      await tester.pump(const Duration(seconds: 5));
      await tester.pump(const Duration(milliseconds: 500));
      expect(find.textContaining('收到 2 条'), findsOneWidget);
      expect(find.textContaining('上次同步'), findsOneWidget);
    });

    testWidgets('已配对 yinxiad 的老配置升级后照旧；关掉之后还能改回来（§19.16 阶段 6）', (tester) async {
      // v0.3.0 及更早的配置文件：有服务器地址和 token，没有 sync.mode 这个键。
      File('${dir.path}${Platform.pathSeparator}config.json')
          .writeAsStringSync('{"version":1,"sync":{"server":"http://nas:8720",'
              '"token":"tok-old","deviceName":"书房"}}');
      config = await loadAppConfig(dir.path);
      _FakeEngine.calls = 0;
      await pumpPage(tester, overrides: [
        syncEngineProvider.overrideWithValue(_FakeEngine(config))
      ]);
      Finder segment(String label) => find.descendant(
          of: find.byType(SegmentedButton<SyncMode>),
          matching: find.text(label));
      Finder advancedSubtitle() => find.descendant(
          of: find.byType(SyncSettingsCard),
          matching: find.textContaining('已配对'));

      // 不用迁移：syncMode 按「配对过」推成 yinxiad，行为和升级前一样。
      expect(config.syncMode, SyncMode.yinxiad);
      expect(find.text('自建服务器'), findsNothing, reason: '不再在选择里');
      expect(
          tester
              .widget<SegmentedButton<SyncMode>>(
                  find.byType(SegmentedButton<SyncMode>))
              .selected,
          isEmpty,
          reason: '经 yinxiad 同步时两档都不选中');
      expect(advancedSubtitle(), findsOneWidget);
      expect(tester.widget<Text>(advancedSubtitle()).data,
          startsWith('已配对 · 上次同步'),
          reason: '正在用它同步，没有「当前没有经它同步」');
      expect(find.text('改用这台服务器同步'), findsNothing);
      // 启动时调度器立刻跑了一轮，定时器也在。
      final container = ProviderScope.containerOf(
          tester.element(find.byType(SyncSettingsCard)));
      expect(container.read(syncSchedulerProvider)?.isRunning, isTrue);
      final startupRounds = _FakeEngine.calls;
      expect(startupRounds, greaterThan(0));

      // 选「关闭」：配对留着，只是不再经它同步；给出改回来的入口。
      await tester.tap(segment('关闭'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      final off = await loadAppConfig(dir.path);
      expect(off.syncMode, SyncMode.off);
      expect(off.syncToken, 'tok-old', reason: '配对不受影响');
      expect(
          tester
              .widget<SegmentedButton<SyncMode>>(
                  find.byType(SegmentedButton<SyncMode>))
              .selected,
          {SyncMode.off});
      expect(container.read(syncSchedulerProvider), isNull, reason: '不再定时同步');
      expect(_FakeEngine.calls, startupRounds, reason: '关掉之后没有再同步');
      expect(advancedSubtitle(), findsOneWidget);
      expect(tester.widget<Text>(advancedSubtitle()).data,
          startsWith('已配对，当前没有经它同步'));
      expect(find.text('已经和这台服务器配对，但现在没有经它同步。'), findsOneWidget);
      expect(find.text('改用这台服务器同步'), findsOneWidget);

      // 改回来：又是 yinxiad，调度器重新起来。
      await tester.tap(find.text('改用这台服务器同步'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      expect((await loadAppConfig(dir.path)).syncMode, SyncMode.yinxiad);
      expect(find.text('改用这台服务器同步'), findsNothing);
      expect(advancedSubtitle(), findsOneWidget);
      expect(tester.widget<Text>(advancedSubtitle()).data,
          startsWith('已配对 · 上次同步'));
      expect(container.read(syncSchedulerProvider)?.isRunning, isTrue);
      expect(_FakeEngine.calls, greaterThan(startupRounds));
    });

    testWidgets('模式：网盘同步未加入时给「启用同步」；没有账号时向导交回「去连接」', (tester) async {
      var openedSources = false;
      await tester.pumpWidget(ProviderScope(
        overrides: [
          appConfigProvider.overrideWithValue(config),
          syncDiscoveryProvider.overrideWithValue(() async => const []),
          mailboxLocationsProvider.overrideWithValue(_NoLocations()),
          mailboxSetupProvider.overrideWithValue(_FakeMailboxSetup(config)),
          mailboxEngineProvider
              .overrideWith((ref) => _FakeMailboxEngine(config)),
          mailboxPeersProvider.overrideWith((ref) async => const []),
        ],
        child: MaterialApp(
          home: Scaffold(
            body: SyncSettingsCard(onOpenSources: () => openedSources = true),
          ),
        ),
      ));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      expect(find.text('启用同步'), findsNothing, reason: '缺省关闭');

      await tester.tap(find.text('网盘同步'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      expect((await loadAppConfig(dir.path)).syncMode, SyncMode.mailbox);
      expect(find.text('启用同步'), findsOneWidget);
      // 自建的 yinxiad 服务器不在选择里：收在「高级」里（§19.16 阶段 6）。
      expect(find.text('自建服务器'), findsNothing);

      // 向导里一个账号都没有 → 「去连接存储账号」→ 设置页切到音乐源。
      await tester.tap(find.text('启用同步'));
      await tester.pumpAndSettle();
      expect(find.text('启用同步'), findsNWidgets(2), reason: '对话框标题同名');
      expect(find.text('去连接存储账号'), findsOneWidget);
      await tester.tap(find.text('去连接存储账号'));
      await tester.pumpAndSettle();
      expect(openedSources, isTrue);
      expect(find.byType(SyncWizard), findsNothing);
      ProviderScope.containerOf(tester.element(find.byType(SyncSettingsCard)))
          .read(syncSchedulerProvider)
          ?.stop();
    });

    testWidgets('已加入同步库：上次同步、位置状态、设备列表；全部连不上变黄；退出同步回关闭', (tester) async {
      config.syncMode = SyncMode.mailbox;
      config.syncLastSyncAt = DateTime.now().millisecondsSinceEpoch;
      await config.save();
      final engine = _FakeMailboxEngine(config);
      final setup = _FakeMailboxSetup(config)
        ..libraryJson = '{"format":"yinxia-sync","libraryId":"lib-x"}';
      await pumpPage(tester, overrides: [
        mailboxEngineProvider.overrideWithValue(engine),
        mailboxSetupProvider.overrideWithValue(setup),
        mailboxPeersProvider.overrideWith((ref) async => [
              const SyncPeer(
                  deviceId: 'p1',
                  name: '书房的电脑',
                  platform: 'windows',
                  lastSeenAt: 1700000000000),
              const SyncPeer(
                  deviceId: 'p2',
                  name: '旧手机',
                  platform: 'android',
                  hidden: true),
            ]),
      ]);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));

      expect(find.text('启用同步'), findsNothing);
      expect(find.text('书房的电脑'), findsOneWidget);
      expect(find.textContaining('Windows · 上次出现'), findsOneWidget);
      expect(find.text('旧手机'), findsNothing, reason: '隐藏的不默认显示');
      expect(find.text('显示已隐藏的设备（1）'), findsOneWidget);
      expect(find.text('本机播放记录不上传'), findsOneWidget);
      expect(find.text('自动同步'), findsOneWidget);
      expect(find.text('自动扫描云端新增歌曲'), findsOneWidget);
      expect(find.text('清理旧同步数据'), findsOneWidget);
      expect(find.text('清理本机留下的同步数据'), findsNothing,
          reason: '还在同步库里，没有「退出后留下的」这一说');
      // 「高级」收着，yinxiad 那套不露出来。
      expect(find.text('服务器地址（如 http://nas:8720）'), findsNothing);

      // 立即同步：假引擎回两个位置的账（一个连不上）→ 行里出现；全连不上 → 黄。
      await tester.tap(find.widgetWithText(FilledButton, '立即同步'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      expect(engine.calls, 1);
      expect(find.text('客厅NAS'), findsOneWidget);
      expect(find.text('正常'), findsOneWidget);
      expect(find.text('连不上：网盘离线'), findsOneWidget);
      expect(find.textContaining('所有同步位置都连不上'), findsOneWidget);
      final card = tester.widget<Card>(find
          .ancestor(of: find.text('多端同步'), matching: find.byType(Card))
          .first);
      expect(card.color, isNotNull, reason: '黄色状态给卡上了色');

      // 显示隐藏的 → 旧手机出现，带「已隐藏」。
      await tester.tap(find.text('显示已隐藏的设备（1）'));
      await tester.pump();
      expect(find.text('旧手机'), findsOneWidget);
      expect(find.textContaining('· 已隐藏'), findsOneWidget);

      // 退出同步：确认 → 密钥清掉、模式回关闭。
      await tester.tap(find.widgetWithText(TextButton, '退出同步'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('退出'));
      await tester.pumpAndSettle();
      expect(setup.left, isTrue);
      expect(config.syncMode, SyncMode.off, reason: 'leave() 按契约把模式改回关闭');
      expect(config.syncLastSyncAt, 0);
      expect(find.text('启用同步'), findsNothing);
      expect(find.text('书房的电脑'), findsNothing, reason: '设备列表随同步库一起收起');
      ProviderScope.containerOf(tester.element(find.byType(SettingsPage)))
          .read(syncSchedulerProvider)
          ?.stop();
    });

    testWidgets('手机窄屏（360px）下网盘同步卡片「立即同步」按钮换行可见且无溢出', (tester) async {
      config.syncMode = SyncMode.mailbox;
      await config.save();
      final engine = _FakeMailboxEngine(config);

      // 模拟老安卓 / iPhone SE 360px 竖屏宽度，和 SettingsPage 相同的 24px 边距。
      tester.view.physicalSize = const Size(360, 1200);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      await tester.pumpWidget(ProviderScope(
        overrides: [
          ...fakePlayerOverrides(),
          appConfigProvider.overrideWithValue(config),
          mailboxEngineProvider.overrideWithValue(engine),
          mailboxSetupProvider.overrideWithValue(_FakeMailboxSetup(config)
            ..libraryJson = '{"format":"yinxia-sync","libraryId":"lib-x"}'),
          mailboxPeersProvider.overrideWith((ref) async => const []),
          mailboxAllLocationsProvider.overrideWith((ref) async => const []),
          mailboxLeftBehindProvider.overrideWith((ref) async => false),
        ],
        child: const MaterialApp(
          home: Scaffold(
            body: SingleChildScrollView(
              padding: EdgeInsets.all(24),
              child: SyncSettingsCard(),
            ),
          ),
        ),
      ));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));

      final syncBtn = find.widgetWithText(FilledButton, '立即同步');
      expect(syncBtn, findsOneWidget);
      final rect = tester.getRect(syncBtn);
      expect(rect.left, greaterThanOrEqualTo(0));
      expect(rect.right, lessThanOrEqualTo(360),
          reason: '「立即同步」按钮必须落在 360px 手机屏幕内，不能被挤出右侧');

      // 点一次触发带错误文案的位置状态行，同样不得溢出。
      await tester.tap(syncBtn);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      expect(engine.calls, 1);
      expect(find.text('连不上：网盘离线'), findsOneWidget);
      expect(tester.takeException(), isNull);
      ProviderScope.containerOf(tester.element(find.byType(SyncSettingsCard)))
          .read(syncSchedulerProvider)
          ?.stop();
    });

    testWidgets('设备只在别的同步位置上：那一行下面和列表前面各有一句提醒', (tester) async {
      config.syncMode = SyncMode.mailbox;
      await config.save();
      final engine = _FakeMailboxEngine(config);
      final now = DateTime.now().millisecondsSinceEpoch;
      SyncLocation account(String id, String name, {bool authorized = true}) =>
          SyncLocation(
              id: id,
              displayName: name,
              kind: 'webdav',
              config: const {},
              provider: authorized ? FakeStorageProvider() : null);
      await pumpPage(tester, overrides: [
        mailboxEngineProvider.overrideWithValue(engine),
        mailboxSetupProvider.overrideWithValue(_FakeMailboxSetup(config)
          ..libraryJson = '{"format":"yinxia-sync","libraryId":"lib-x"}'),
        mailboxAllLocationsProvider.overrideWith((ref) async => [
              account('nas', '客厅NAS'),
              account('usb', 'U盘'),
              account('cloud', '云端硬盘', authorized: false),
            ]),
        mailboxPeersProvider.overrideWith((ref) async => [
              SyncPeer(
                  deviceId: 'p1',
                  name: '书房的电脑',
                  platform: 'windows',
                  lastSeenAt: now,
                  locations: const ['nas']),
              SyncPeer(
                  deviceId: 'p2',
                  name: '手机',
                  platform: 'android',
                  lastSeenAt: now,
                  locations: const ['cloud']),
              SyncPeer(
                  deviceId: 'p3',
                  name: '笔记本',
                  platform: 'windows',
                  lastSeenAt: now,
                  locations: const ['usb']),
            ]),
      ]);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));

      // 还没跑过一轮：只看账号——手机只在本机没授权的「云端硬盘」上；书房的电脑
      // 和手机没有共同的同步位置。
      const cloudHint = '本机还没授权「云端硬盘」，收不到这台设备的更新。';
      expect(find.text(cloudHint), findsOneWidget);
      expect(
          find.text('按本机看得到的位置：「书房的电脑」只出现在「客厅NAS」，'
              '「手机」只出现在「云端硬盘」。它们没有共同的同步位置，互相看不到对方的改动。'),
          findsOneWidget);
      expect(find.textContaining('收不到这台设备的更新'), findsOneWidget);
      expect(
          find.descendant(
              of: find.ancestor(
                  of: find.text(cloudHint), matching: find.byType(ListTile)),
              matching: find.text('手机')),
          findsOneWidget,
          reason: '提示写在那一台设备自己的那一行里');

      // 立即同步：假引擎的账里「U盘」连不上 → 笔记本那一行也多一句。
      await tester.tap(find.widgetWithText(FilledButton, '立即同步'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      expect(find.text('本机这次连不上「U盘」，收不到这台设备的更新。'), findsOneWidget);
      expect(find.textContaining('收不到这台设备的更新'), findsNWidgets(2));
      ProviderScope.containerOf(tester.element(find.byType(SettingsPage)))
          .read(syncSchedulerProvider)
          ?.stop();
    });

    testWidgets('清理旧同步数据：先列出要删的和没检查到的位置，确认了才删', (tester) async {
      config.syncMode = SyncMode.mailbox;
      await config.save();
      final cleanup = _FakeMailboxCleanup()
        ..plan = CleanupPlan(targets: [
          CleanupTarget(
              kind: CleanupTargetKind.oldLibrary,
              accountId: 'nas',
              displayName: '客厅NAS',
              libraryId: 'lib-old',
              paths: const ['.yinxia-sync/v1/lib-old'],
              provider: FakeStorageProvider(),
              deviceCount: 2),
        ], skipped: const [
          CleanupSkip(displayName: 'U盘', reason: '这次没法检查：网盘离线'),
        ]);
      await pumpPage(tester, overrides: [
        mailboxEngineProvider.overrideWithValue(_FakeMailboxEngine(config)),
        mailboxSetupProvider.overrideWithValue(_FakeMailboxSetup(config)
          ..libraryJson = '{"format":"yinxia-sync","libraryId":"lib-x"}'),
        mailboxCleanupProvider.overrideWithValue(cleanup),
      ]);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));

      await tester.tap(find.text('清理旧同步数据'));
      await tester.pumpAndSettle();
      expect(cleanup.scans, 1);
      expect(find.text('清理旧同步数据？'), findsOneWidget);
      expect(find.text('「客厅NAS」：以前的同步库（2 台设备的数据）'), findsOneWidget);
      expect(find.text('「U盘」这次没法检查：网盘离线'), findsOneWidget);
      expect(find.text('还在用以前那个同步库的设备要重新加入现在的同步库。'), findsOneWidget);

      // 取消：什么都不删。
      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();
      expect(cleanup.runs, 0);

      await tester.tap(find.text('清理旧同步数据'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('清理'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      expect(cleanup.runs, 1);
      expect(find.text('已删掉 1 个目录；「U盘」这次没法检查：网盘离线'), findsOneWidget);
      ProviderScope.containerOf(tester.element(find.byType(SettingsPage)))
          .read(syncSchedulerProvider)
          ?.stop();
    });

    testWidgets('退出同步之后给出「清理本机留下的同步数据」；清理过就不再提示', (tester) async {
      config.syncMode = SyncMode.mailbox;
      await config.save();
      final setup = _FakeMailboxSetup(config)
        ..libraryJson = '{"format":"yinxia-sync","libraryId":"lib-x"}';
      final cleanup = _FakeMailboxCleanup();
      await pumpPage(tester, overrides: [
        mailboxEngineProvider.overrideWithValue(_FakeMailboxEngine(config)),
        mailboxSetupProvider.overrideWithValue(setup),
        mailboxCleanupProvider.overrideWithValue(cleanup),
        mailboxRepositoryProvider.overrideWithValue(_FakeMailboxRepo(
            const SyncStatus(
                deviceId: 'me',
                latestSeq: 0,
                pushCursor: 0,
                pullCursor: 0,
                pending: 0,
                libraryId: 'lib-x'))),
      ]);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      expect(find.text('清理本机留下的同步数据'), findsNothing);

      // 退出：位置上本机的目录还在。
      await tester.tap(find.widgetWithText(TextButton, '退出同步'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('退出'));
      await tester.pumpAndSettle();
      expect(find.text('清理本机留下的同步数据'), findsOneWidget);
      expect(find.textContaining('其他设备的列表里还会显示本机'), findsOneWidget);

      // 清理：各处都没有东西可删 → 记下「清理过」，提示收起。「已退出同步」
      // 那条提示还挂着（新的要等它走了才出来），先把时间拨过去。
      await tester.pump(const Duration(seconds: 6));
      await tester.pumpAndSettle();
      await tester.tap(find.text('清理本机留下的同步数据'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      expect(cleanup.scans, 1);
      expect(cleanup.runs, 0);
      expect(find.text('没有找到可以清理的旧同步数据'), findsOneWidget);
      expect(config.syncLeftoverCleaned, isTrue);
      expect((await loadAppConfig(dir.path)).syncLeftoverCleaned, isTrue);
      expect(find.text('清理本机留下的同步数据'), findsNothing);
      ProviderScope.containerOf(tester.element(find.byType(SettingsPage)))
          .read(syncSchedulerProvider)
          ?.stop();
    });

    testWidgets('已配对的配置直接显示同步态；解除配对清 token', (tester) async {
      config.syncServer = 'http://nas:8720';
      config.syncToken = 'tok-existing';
      config.syncLastSyncAt = 0;
      await config.save();
      await pumpPage(tester, overrides: [
        syncEngineProvider.overrideWithValue(_FakeEngine(config)),
      ]);
      await tester.pump(const Duration(milliseconds: 100));

      expect(find.textContaining('已配对 · 上次同步：'), findsOneWidget);
      expect(find.widgetWithText(TextField, '服务器地址（如 http://nas:8720）'),
          findsOneWidget);

      await tester.tap(find.widgetWithText(OutlinedButton, '解除配对'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      await tester.pump(const Duration(milliseconds: 100));
      final reloaded = await loadAppConfig(dir.path);
      expect(reloaded.syncToken, isEmpty);
      expect(reloaded.syncMode, SyncMode.off, reason: '解除配对后模式跟着回关闭');
      expect(find.widgetWithText(FilledButton, '配对'), findsOneWidget);
    });

    testWidgets('自动同步：配对了就起调度器立刻跑一轮；关掉停、改间隔重起', (tester) async {
      config.syncServer = 'http://nas:8720';
      config.syncToken = 'tok-existing';
      await config.save();
      _FakeEngine.calls = 0;
      await pumpPage(tester, overrides: [
        syncEngineProvider.overrideWithValue(_FakeEngine(config)),
      ]);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      // 壳不在场（这里只 pump 了 SettingsPage），调度器由卡片 watch 起来。
      expect(find.text('自动同步'), findsOneWidget);
      expect(_FakeEngine.calls, 1);
      final autoSwitch = find.descendant(
        of: find.ancestor(of: find.text('自动同步'), matching: find.byType(Row)),
        matching: find.byType(Switch),
      );

      // 关掉自动同步：调度器重建但不 start，不再有新的轮次。
      await tester.tap(autoSwitch);
      await tester.pump();
      await tester.pump(const Duration(minutes: 30));
      expect((await loadAppConfig(dir.path)).syncAutoSync, isFalse);
      expect(_FakeEngine.calls, 1);

      // 打开：立刻又一轮。
      await tester.tap(autoSwitch);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      expect((await loadAppConfig(dir.path)).syncAutoSync, isTrue);
      expect(_FakeEngine.calls, 2);

      // 改间隔：写进 config，调度器重起（再跑一轮）。
      await tester.tap(find.text('每 15 分钟'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      await tester.tap(find.text('每 30 分钟').last);
      await tester.pump();
      // 菜单收起有出场动画，让它播完再数。
      await tester.pump(const Duration(seconds: 1));
      expect((await loadAppConfig(dir.path)).syncAutoSyncMinutes, 30);
      expect(_FakeEngine.calls, 3);
      expect(find.text('每 30 分钟'), findsOneWidget);
      // 调度器的周期计时器挂在 provider 上，比 widget 树活得久：测试收尾前
      // 显式停掉，不然 "A Timer is still pending" 断言挂。
      ProviderScope.containerOf(tester.element(find.byType(SettingsPage)))
          .read(syncSchedulerProvider)
          ?.stop();
    });

    testWidgets('网盘同步卡：自动扫描云端新增歌曲开关落盘，点「扫描云端新歌」触发增量扫描', (tester) async {
      config.syncMode = SyncMode.mailbox;
      config.syncLastSyncAt = DateTime.now().millisecondsSinceEpoch;
      await config.save();
      var scanCalls = 0;
      final scheduler = RemoteScanScheduler(
        runScan: () async {
          scanCalls++;
          return const RemoteScanSummary(scannedRoots: 1, added: 3, updated: 1);
        },
      );
      addTearDown(scheduler.dispose);
      await pumpPage(tester, overrides: [
        mailboxEngineProvider.overrideWithValue(_FakeMailboxEngine(config)),
        mailboxSetupProvider.overrideWithValue(_FakeMailboxSetup(config)
          ..libraryJson = '{"format":"yinxia-sync","libraryId":"lib-x"}'),
        mailboxPeersProvider.overrideWith((ref) async => const []),
        remoteScanSchedulerProvider.overrideWithValue(scheduler),
      ]);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));

      expect(find.text('自动扫描云端新增歌曲'), findsOneWidget);
      final scanBtn = find.widgetWithText(OutlinedButton, '扫描云端新歌');
      expect(scanBtn, findsOneWidget);

      await tester.tap(scanBtn);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      expect(scanCalls, 1);
      expect(find.text('已扫描 1 个远程目录：新增 3 首，更新 1 首'), findsOneWidget);

      final scanSwitch = find.descendant(
        of: find.ancestor(
            of: find.text('自动扫描云端新增歌曲'), matching: find.byType(Row)),
        matching: find.byType(Switch),
      );
      await tester.tap(scanSwitch);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      expect((await loadAppConfig(dir.path)).remoteAutoScan, isFalse);

      ProviderScope.containerOf(tester.element(find.byType(SettingsPage)))
          .read(syncSchedulerProvider)
          ?.stop();
    });
  });
  group('播放卡（FR-5.7 无缝 / FR-5.8 均衡器）', () {
    testWidgets('无缝开关和均衡器经 PlayerService 打到后端，并写回 config.json', (tester) async {
      await pumpPage(tester);
      expect(find.text('无缝播放'), findsOneWidget);
      expect(player.backend.lastGapless, isNull); // 启动时那一下是 player_providers 的事

      final card =
          find.ancestor(of: find.text('无缝播放'), matching: find.byType(Card));
      final switches = find.descendant(of: card, matching: find.byType(Switch));
      // 无缝 / 淡入淡出 / （Windows）拔耳机暂停 + WASAPI 独占直通 / 均衡器。
      expect(switches, findsNWidgets(Platform.isWindows ? 5 : 3));

      // 关无缝：后端收到 false，config 落盘。
      await tester.tap(switches.first);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      expect(player.backend.lastGapless, isFalse);
      expect((await loadAppConfig(dir.path)).playbackGapless, isFalse);

      // Windows 独占直通开关：打到后端并落盘。
      if (Platform.isWindows) {
        await tester.tap(switches.at(3));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 100));
        expect(player.backend.lastAudioExclusive, isTrue);
        expect((await loadAppConfig(dir.path)).playbackAudioExclusive, isTrue);
      }

      // 开均衡器：后端收到 7 个 0（还没拧），预设条出现（含调校后的「通透增强」）。
      await tester.tap(switches.last);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      expect(player.backend.lastEq, List.filled(7, 0.0));
      expect(find.text('通透增强'), findsOneWidget);
      expect(find.text('低音增强'), findsOneWidget);

      // 点预设「通透增强」：增益按 0.5 dB 精度打到后端并落盘。
      await tester.tap(find.text('通透增强'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      expect(player.backend.lastEq, [2.5, 1.5, -0.5, 0.5, 1.5, 2.5, 2.0]);

      // 点预设「低音增强」：增益和后端都换。
      await tester.tap(find.text('低音增强'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      expect(player.backend.lastEq, [6.0, 4.0, 2.0, 0.0, 0.0, 0.0, 0.0]);
      final reloaded = await loadAppConfig(dir.path);
      expect(reloaded.eqEnabled, isTrue);
      expect(reloaded.eqGains, [6.0, 4.0, 2.0, 0.0, 0.0, 0.0, 0.0]);

      // 关均衡器：后端收到 null = 关。
      await tester.tap(switches.last);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      expect(player.backend.lastEq, isNull);
      expect((await loadAppConfig(dir.path)).eqEnabled, isFalse);
    });

    testWidgets('交叉淡化滑块：缺省关；拖动时打到播放器，松手写回 config.json', (tester) async {
      await pumpPage(tester);
      expect(find.text('交叉淡化'), findsOneWidget);
      expect(find.text('关'), findsOneWidget);
      expect(player.service.crossfadeSeconds, 0);

      // 均衡器关着，卡里只有交叉淡化这一个滑块。
      final slider = find.descendant(
        of: find.ancestor(of: find.text('交叉淡化'), matching: find.byType(Card)),
        matching: find.byType(Slider),
      );
      expect(slider, findsOneWidget);

      // 往右拖：值跟着走，播放器当场收到。
      await tester.drag(slider, const Offset(600, 0));
      await tester.pump();
      final seconds = player.service.crossfadeSeconds;
      expect(seconds, inInclusiveRange(1, kMaxCrossfadeSeconds));
      expect(find.text('$seconds 秒'), findsOneWidget);
      expect(find.text('关'), findsNothing);
      expect((await loadAppConfig(dir.path)).playbackCrossfade, seconds);

      // 拖回最左边就是关。
      await tester.drag(slider, const Offset(-2000, 0));
      await tester.pump();
      expect(player.service.crossfadeSeconds, 0);
      expect(find.text('关'), findsOneWidget);
      expect((await loadAppConfig(dir.path)).playbackCrossfade, 0);
    });
  });

  group('备份与恢复（FR-6.5）', () {
    testWidgets('导出 → 写文件；恢复 → 先确认再导入，报账', (tester) async {
      final repo = _FakeBackupRepo();
      await pumpPage(tester, overrides: [
        backupRepositoryProvider.overrideWithValue(repo),
      ]);
      await tester.pump(const Duration(milliseconds: 100));
      expect(find.text('导出备份…'), findsOneWidget);

      await tester.tap(find.text('导出备份…'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      expect(repo.exported, 1);
      expect(find.textContaining('已备份到'), findsOneWidget);

      // 恢复：先弹确认，取消什么都不做；确认了才导入。
      await tester.tap(find.text('从备份恢复…'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      expect(find.text('从备份恢复？'), findsOneWidget);
      await tester.tap(find.text('取消'));
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));
      expect(repo.imported, 0);

      await tester.tap(find.text('从备份恢复…'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      await tester.tap(find.text('选择文件…'));
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));
      await tester.pump(const Duration(milliseconds: 100));
      expect(repo.imported, 1);
      // 上一条「已备份到」还在 SnackBar 队列里：让它播完（入场 + 4s 停留 + 出场）。
      await tester.pump(const Duration(seconds: 5));
      await tester.pump(const Duration(seconds: 5));
      await tester.pump(const Duration(seconds: 5));
      await tester.pump(const Duration(milliseconds: 500));
      expect(find.textContaining('导入 4 条'), findsOneWidget);
    });
  });

  group('同步卡 · mDNS 发现（§6.8）', () {
    // 发现列表在「高级」里：展开时自动找一轮。
    Future<void> openAdvanced(WidgetTester tester) async {
      await tester.tap(find.text('高级（自建 yinxiad 服务器）'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 500));
    }

    testWidgets('展开「高级」自动找一轮；列表点一条把地址填进去', (tester) async {
      var calls = 0;
      await pumpPage(tester, discover: () async {
        calls++;
        return const [
          DiscoveredServer(
              host: '192.168.1.20',
              port: 8720,
              name: '客厅 NAS',
              version: '1.2.3',
              tls: false,
              fingerprint: ''),
          DiscoveredServer(
              host: '192.168.1.21',
              port: 8720,
              name: '书房',
              version: '1.2.3',
              tls: true,
              fingerprint: 'AA:BB:CC:DD:EE:FF:00:11'),
        ];
      });
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      expect(calls, 0, reason: '「高级」收着时不找');
      await openAdvanced(tester);
      await tester.pump(const Duration(milliseconds: 100));
      expect(calls, 1); // 自动找了一轮
      expect(find.text('发现的同步服务器'), findsOneWidget);
      expect(find.text('客厅 NAS · 192.168.1.20:8720'), findsOneWidget);
      expect(find.text('书房 · 192.168.1.21:8720'), findsOneWidget);
      expect(find.textContaining('HTTP（明文）'), findsOneWidget);
      expect(find.textContaining('HTTPS · 指纹 AA:BB:CC…'), findsOneWidget);

      // 点 TLS 那台：地址框填成 https://…；「刷新」再来一轮。
      await tester.tap(find.text('书房 · 192.168.1.21:8720'));
      await tester.pump();
      expect(
        tester
            .widget<TextField>(
                find.widgetWithText(TextField, '服务器地址（如 http://nas:8720）'))
            .controller!
            .text,
        'https://192.168.1.21:8720',
      );
      await tester.tap(find.byTooltip('重新找'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      expect(calls, 2);
    });

    testWidgets('一台都没找到：提示去确认 yinxiad 在跑', (tester) async {
      await pumpPage(tester);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      expect(find.textContaining('没找到'), findsNothing);
      await openAdvanced(tester);
      await tester.pump(const Duration(milliseconds: 100));
      expect(find.textContaining('没找到'), findsOneWidget);
    });
  });

  group('监视文件夹开关（§13.1）', () {
    testWidgets('切开关写进 config.json，关掉时停掉旧表', (tester) async {
      final watcher = _CountingWatcher();
      await pumpPage(
        tester,
        watcherOverride: folderWatcherProvider.overrideWith((ref) {
          if (!ref.watch(appConfigProvider).watchFoldersEffective) return null;
          ref.onDispose(watcher.stop);
          unawaited(watcher.start());
          return watcher;
        }),
      );
      await tester.pump(const Duration(milliseconds: 100));
      expect(find.text('监视音乐文件夹'), findsOneWidget);
      expect(watcher.started, 1); // 桌面缺省开 → provider 建了表

      // 点标题行就能切（SwitchListTile 整行可点）。
      await tester.tap(find.text('监视音乐文件夹'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      expect(watcher.stopped, isTrue); // 关掉：旧表停了
      expect((await loadAppConfig(dir.path)).watchFolders, isFalse);

      await tester.tap(find.text('监视音乐文件夹'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      expect((await loadAppConfig(dir.path)).watchFolders, isTrue);
    });
  });

  group('歌词卡（design.md §6.2「在线歌词」）', () {
    testWidgets('缺省开着；关掉落盘，两家的开关跟着收起', (tester) async {
      await pumpPage(tester);
      expect(config.lyricsOnline, isTrue);
      expect(find.widgetWithText(SwitchListTile, '在线歌词'), findsOneWidget);
      expect(find.text('QQ 音乐'), findsOneWidget);
      expect(find.text('LRCLIB'), findsOneWidget);

      await tester.tap(find.widgetWithText(SwitchListTile, '在线歌词'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      expect(config.lyricsOnline, isFalse);
      expect(find.text('QQ 音乐'), findsNothing);
      expect(find.text('LRCLIB'), findsNothing);

      final reloaded = await loadAppConfig(dir.path);
      expect(reloaded.lyricsOnline, isFalse);
    });

    testWidgets('桌面悬浮歌词：开关落盘，打开时让原生显示窗口', (tester) async {
      final host = FakeDesktopHost();
      addTearDown(host.close);
      await pumpPage(tester,
          overrides: [desktopHostProvider.overrideWithValue(host)]);
      expect(find.widgetWithText(SwitchListTile, '桌面悬浮歌词'), findsOneWidget);
      expect(host.calls, isEmpty);

      await tester.tap(find.widgetWithText(SwitchListTile, '桌面悬浮歌词'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      expect(config.lyricsFloating, isTrue);
      expect(host.lastArgs('floatingLyricsShow')!['y'], -1);
      // 没在播：推一行空的，窗口是透明的。
      expect(host.floatingLines, [('', '')]);

      // 开着的时候多一个「锁定」开关：锁上之后那个窗口鼠标点不到，只能从这里
      // （或播放页的锁）解开。
      final lock = find.widgetWithText(SwitchListTile, '锁定桌面歌词');
      expect(lock, findsOneWidget);
      await tester.tap(lock);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      expect(config.lyricsFloatingLocked, isTrue);
      expect(host.lastArgs('floatingLyricsOptions')!['locked'], isTrue);
      expect((await loadAppConfig(dir.path)).lyricsFloatingLocked, isTrue);

      await tester.tap(find.widgetWithText(SwitchListTile, '桌面悬浮歌词'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      expect(config.lyricsFloating, isFalse);
      expect(host.count('floatingLyricsHide'), 1);
      final reloaded = await loadAppConfig(dir.path);
      expect(reloaded.lyricsFloating, isFalse);
    });

    testWidgets('某一家的开关落盘', (tester) async {
      await pumpPage(tester);
      await tester.tap(find.widgetWithText(SwitchListTile, 'LRCLIB'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      expect(config.lyricsProviderEnabled('lrclib'), isFalse);
      expect(config.lyricsProviderEnabled('qq'), isTrue);
      final reloaded = await loadAppConfig(dir.path);
      expect(reloaded.enabledLyricsProviders, ['qq']);
    });
  });
}

class _FakePairingServer implements SyncServer {
  (String, String)? pairedWith;

  @override
  Future<void> checkHealth() async {}

  @override
  Future<PairingResult> pair(String code, String deviceName) async {
    pairedWith = (code, deviceName);
    return const PairingResult(token: 'tok-fake');
  }

  @override
  Future<SyncChanges> pull(int cursor,
          {int limit = SyncApplyReport.kPullLimit,
          String? excludeDevice}) async =>
      const SyncChanges(changes: [], nextSeq: 0, latestSeq: 0);

  @override
  Future<SyncApplyReport> push(List<Map<String, dynamic>> changes) async =>
      const SyncApplyReport(
          applied: 0, stale: 0, duplicate: 0, unresolved: 0, failed: 0);

  @override
  Future<({int total, List<Map<String, dynamic>> items})> listTracks(
          {int offset = 0, int limit = 200}) async =>
      (total: 0, items: const <Map<String, dynamic>>[]);

  @override
  String trackStreamUrl(String serverTrackId) => '';

  @override
  Map<String, String> get authHeaders => const {};
}

/// 假引擎：拿着**真的** AppConfig，syncOnce 回一份固定的账并记时间；unpair
/// 走父类的真实实现（清 token → save → repo.reset，repo 是不会连核心的空壳）。
class _FakeEngine extends SyncEngine {
  _FakeEngine(this.config) : super(_NoRepo(), _FakePairingServer(), config);
  final AppConfig config;

  /// syncOnce 被调了几次（调度器的「立刻一轮」靠它数）。
  static int calls = 0;

  @override
  Future<SyncReport> syncOnce() async {
    calls++;
    config.syncLastSyncAt = DateTime.now().millisecondsSinceEpoch;
    return const SyncReport(
      pulled: 2,
      pushed: 1,
      applied: 2,
      stale: 0,
      duplicate: 0,
      unresolved: 0,
      failed: 0,
      pending: 0,
    );
  }
}

class _NoRepo implements SyncRepository {
  @override
  Future<void> reset() async {}

  @override
  dynamic noSuchMethod(Invocation invocation) => throw UnimplementedError();
}

class _FakeBackupRepo extends BackupRepository {
  _FakeBackupRepo() : super(_NoCore(), _NoFiles());

  int exported = 0;
  int imported = 0;

  @override
  Future<String?> exportToFile() async {
    exported++;
    return 'D:/backup/yinxia-backup.json';
  }

  @override
  Future<BackupReport?> importFromFile() async {
    imported++;
    return const BackupReport(
      favorites: 1,
      playlists: 1,
      items: 1,
      history: 1,
      playStates: 0,
      applied: 3,
      stale: 0,
      duplicate: 0,
      unresolved: 0,
      failed: 0,
      historyAdded: 1,
      playStatesApplied: 0,
    );
  }
}

class _NoFiles implements BackupFiles {
  @override
  Future<String?> pickOpenPath() async => null;
  @override
  Future<String?> pickSavePath() async => null;
}

/// 记账的假表：不碰文件系统，只数 start / stop。
class _CountingWatcher extends FolderWatcher {
  _CountingWatcher() : super(_NoLibrary());
  int started = 0;
  bool stopped = false;

  @override
  Future<void> start() async {
    started++;
  }

  @override
  Future<void> stop() async {
    stopped = true;
  }
}

class _NoLibrary extends LibraryRepository {
  _NoLibrary() : super(_NoCore());

  @override
  Future<List<LibraryRoot>> roots() async => const [];

  @override
  Stream<Map<String, dynamic>> get scanDone => const Stream.empty();
}

class _NoCore implements CoreClient {
  @override
  dynamic noSuchMethod(Invocation invocation) => throw UnimplementedError();
}

/// 只记「移除目录」时带了哪个 deleteTracks——对话框两个选项的区别就在这。
class _RecordingLibrary extends LibraryRepository {
  _RecordingLibrary() : super(_NoCore());

  final removed = <(String, bool)>[];

  @override
  Future<void> removeRoot(String rootId, {bool deleteTracks = false}) async {
    removed.add((rootId, deleteTracks));
  }
}

// —— 网盘同步（§19.14）那几条用例的假件 ——

class _NoLocations implements SyncLocationSource {
  @override
  Future<List<SyncLocation>> locations({bool includeUnused = false}) async =>
      const [];
}

class _NoKeys implements MailboxKeyStore {
  @override
  Future<StoredMailboxKey?> read() async => null;
  @override
  Future<void> write(StoredMailboxKey v) async {}
  @override
  Future<void> clear() async {}
}

/// 假的创建 / 加入 / 退出：只记一笔。
/// 假的创建 / 加入：只改内存里的状态。`leave()` 照真 MailboxSetup 的契约
/// （design.md §19.12：清凭证、模式改回 off、上次同步清零）——设置卡「退出同步」
/// 之后显示什么，全靠这几条。
class _FakeMailboxSetup implements MailboxSetupApi {
  _FakeMailboxSetup(this.config);

  final AppConfig config;
  String? libraryJson;
  bool left = false;

  @override
  Future<String?> currentLibraryJson() async => libraryJson;
  @override
  Future<String?> libraryJsonAt(SyncLocation location) async => null;
  @override
  Future<String> create(String passphrase, List<SyncLocation> locations) async {
    libraryJson = '{"format":"yinxia-sync","libraryId":"lib-new"}';
    return 'lib-new';
  }

  @override
  Future<bool> join(String passphrase, List<SyncLocation> locations) async =>
      true;
  @override
  Future<List<SyncLocation>> propagateLibraryJson(
          List<SyncLocation> locations) async =>
      const [];

  @override
  Future<void> leave() async {
    libraryJson = null;
    left = true;
    if (config.syncMode == SyncMode.mailbox) config.syncMode = SyncMode.off;
    config.syncLastSyncAt = 0;
    config.syncLeftoverCleaned = false;
  }
}

/// 假的投递箱仓库：只报得出本机的身份（退出之后还记不记得同步库）。
class _FakeMailboxRepo extends MailboxRepository {
  _FakeMailboxRepo(this.identity) : super(_NoCore());

  final SyncStatus identity;

  @override
  Future<SyncStatus> status() async => identity;
}

/// 假的清理：扫描回一份固定的清单，删只记账。
class _FakeMailboxCleanup implements MailboxCleanupApi {
  CleanupPlan plan = const CleanupPlan(targets: [], skipped: []);
  int scans = 0;
  int runs = 0;

  @override
  Future<CleanupPlan> scan() async {
    scans++;
    return plan;
  }

  final removedPeers = <String>[];

  @override
  Future<CleanupReport> run(CleanupPlan plan) async {
    runs++;
    return CleanupReport(
        deleted: plan.targets.fold(0, (n, t) => n + t.paths.length),
        failed: const []);
  }

  @override
  Future<CleanupReport> removePeer(String peerDeviceId) async {
    removedPeers.add(peerDeviceId);
    return const CleanupReport(deleted: 1, failed: []);
  }
}

/// 假的投递箱引擎：syncOnce 回一份「一个位置正常、一个连不上」的账，并像真引擎
/// 那样通知 rounds；通知过后算「全部连不上」（unreachable），好验黄色状态。
class _FakeMailboxEngine extends MailboxEngine {
  _FakeMailboxEngine(this.config)
      : super(
            repo: MailboxRepository(_NoCore()),
            locations: _NoLocations(),
            keys: _NoKeys(),
            config: config,
            platform: 'windows');

  final AppConfig config;
  int calls = 0;

  @override
  bool get unreachable => calls > 0;

  @override
  Future<SyncReport> syncOnce() async {
    calls++;
    config.syncLastSyncAt = DateTime.now().millisecondsSinceEpoch;
    const report = SyncReport(
      pulled: 0,
      pushed: 1,
      applied: 0,
      stale: 0,
      duplicate: 0,
      unresolved: 0,
      failed: 0,
      pending: 0,
      locations: [
        SyncLocationStatus(accountId: 'nas', displayName: '客厅NAS', ok: true),
        SyncLocationStatus(
            accountId: 'usb', displayName: 'U盘', ok: false, error: '网盘离线'),
      ],
    );
    lastReport = report;
    rounds.tick();
    return report;
  }
}
