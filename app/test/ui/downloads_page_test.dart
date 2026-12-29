// §10.2 的 M5 下载队列页用例，对着真 DLL 跑（和 songs_page_test 同一立场：
// UI 测试假核心等于自证）。两条路各有各的用意：
//   · 不 configure（start 栅栏关着）→ 任务永远排着，全程不碰网络：
//     排队/取消/删记录的状态流转；
//   · configure 放行 + 死端口 URL → 任务失败。取消和失败都是事件驱动 UI
//     （download.done / download.error），FakeAsync 不泵原生端口消息
//     （§15.7 陷阱 3）——每个等待循环里先 runAsync 转真实事件循环，再
//     pump 送帧。
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'package:yinxia/config/app_config.dart';
import 'package:yinxia/config/providers.dart';
import 'package:yinxia/core/models/download.dart';
import 'package:yinxia/features/downloads/album_export.dart';
import 'package:yinxia/features/downloads/data/download_repository.dart';
import 'package:yinxia/features/downloads/providers.dart';
import 'package:yinxia/features/downloads/saved_downloads.dart';
import 'package:yinxia/features/library/data/library_repository.dart';
import 'package:yinxia/features/library/providers.dart';
import 'package:yinxia/platform/desktop_host.dart';
import 'package:yinxia/ui/downloads/downloads_page.dart';
import 'package:yinxia/ui/downloads/qq_music_downloader_dialog.dart';

import '../core_test_util.dart';

void main() {
  group('DownloadsPage',
      skip: coreLibraryAvailable ? null : kNoCoreLibraryReason, () {
    const deadUrl = 'http://127.0.0.1:1/never';

    Future<CoreFixture> fixture() async =>
        CoreFixture.open(registerTeardown: false);

    Future<void> pumpPage(WidgetTester tester, CoreFixture f,
        {List<Override> extra = const []}) async {
      await tester.pumpWidget(ProviderScope(
        overrides: [
          appConfigProvider.overrideWithValue(AppConfig.forTesting()),
          coreClientProvider.overrideWithValue(f.core),
          downloadSettingsProvider.overrideWith(
              (ref) async => DownloadSettings(dir: f.sub('Yinxia'))),
          ...extra,
        ],
        // 页面在 AppShell 里由外层 Scaffold 提供 Material，直接挂测试自己包。
        child: const MaterialApp(home: Scaffold(body: DownloadsPage())),
      ));
      // 不用 pumpAndSettle：跑着的任务在总大小未知时是无限动画的不确定
      // 进度条（downloads_page 的注释），settle 永远等不到。有界泵几帧。
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
    }

    /// 事件驱动的等待循环（§15.7 陷阱 3）：runAsync 转真实事件循环收
    /// download.done / download.error，pump 送帧重绘。
    Future<bool> waitFor(WidgetTester tester, Finder finder,
        {int rounds = 100}) async {
      for (var i = 0; i < rounds; i++) {
        await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 50)));
        await tester.pump();
        if (finder.evaluate().isNotEmpty) return true;
      }
      return false;
    }

    testWidgets('空队列给指引文案', (tester) async {
      final f = await fixture();
      await pumpPage(tester, f);

      expect(find.text('没有下载任务'), findsOneWidget);
      expect(find.textContaining('去发现页搜一首歌'), findsOneWidget);

      await f.finishInBody();
    });

    testWidgets('Windows 自动打开随包的 QQ 音乐下载器并扫描实际下载目录', (tester) async {
      final f = await fixture();
      final dir = f.sub('Yinxia');
      writeWav('$dir/外部下载.wav');
      final bundle = Directory(f.sub('qqmusic-downloader'))..createSync();
      final exe = File.fromUri(bundle.uri.resolve('python.exe'))..createSync();
      File.fromUri(bundle.uri.resolve('run_downloader.py')).createSync();
      const channel = MethodChannel('yinxia/test-qq-music-downloader');
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      final calls = <MethodCall>[];
      messenger.setMockMethodCallHandler(channel, (call) async {
        calls.add(call);
        return true;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      await pumpPage(tester, f, extra: [
        qqMusicDownloaderDirectoryProvider.overrideWithValue(bundle),
        desktopHostProvider.overrideWithValue(
          DesktopHost(channel: channel, supported: true),
        ),
      ]);

      await tester.tap(find.byTooltip('QQ 音乐下载器'));
      await tester.pumpAndSettle();
      expect(find.text('选择下载器…'), findsNothing);
      await tester.runAsync(() => tester.tap(find.text('打开下载器')));
      expect(await waitFor(tester, find.textContaining('下载完成后')), isTrue);
      expect(calls.single.method, 'openQqMusicDownloader');
      expect(
          calls.single.arguments, {'executable': exe.path, 'directory': dir});

      await tester.runAsync(() => tester.tap(find.text('扫描入库')));
      expect(await waitFor(tester, find.text('正在扫描下载目录。')), isTrue);
      final library = LibraryRepository(f.core);
      final scanned = await tester.runAsync(() async {
        await waitForScan(f.core);
        return (
          roots: await library.roots(),
          songs: await library.queryTracks()
        );
      });
      expect(scanned!.roots.single.path.replaceAll('/', '\\'), dir);
      expect(scanned.songs.items.single.title, '外部下载');

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.runAsync(f.finishInBody);
    }, skip: !Platform.isWindows);

    testWidgets('排队 → 取消 → 删记录，全程不碰网络', (tester) async {
      // 不 configure：start 栅栏关着，队列不会被放行——这正是这条路能
      // 离线测状态流转的原因（download_repository_test 的同款思路）。
      final f = await fixture();
      final repo = DownloadRepository(f.core);
      await repo.enqueue(const DownloadRequest(
        sourceId: 'fake',
        remoteId: 'r1',
        url: deadUrl,
        format: 'mp3',
        title: '排队之歌',
        artist: '艺术家甲',
      ));
      await repo.enqueue(const DownloadRequest(
        sourceId: 'fake',
        remoteId: 'r2',
        url: deadUrl,
        format: 'mp3',
        title: '第二首',
        artist: '艺术家乙',
      ));
      await pumpPage(tester, f);

      expect(find.text('排队之歌'), findsOneWidget);
      expect(find.text('第二首'), findsOneWidget);
      expect(find.textContaining('排队中'), findsNWidgets(2));

      // 找「某一行里」的按钮：list 是最近入队在前，别赌顺序。
      Finder rowOf(String title) =>
          find.ancestor(of: find.text(title), matching: find.byType(ListTile));
      Finder inRow(String title, Finder icon) =>
          find.descendant(of: rowOf(title), matching: icon);

      // 取消第一首。pause/resume/cancel/remove 不发事件，页面在操作完成
      // 后自己失效列表（downloads_page 的 _actions 注释）——pump 就够，
      // 不用等事件循环。
      await tester.tap(inRow('排队之歌', find.byIcon(Icons.close)));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      expect(find.textContaining('已取消'), findsOneWidget);
      expect(find.textContaining('排队中'), findsOneWidget);

      // 删掉取消的那条记录（文件本来就没有，删记录即删行）。
      await tester.tap(inRow('排队之歌', find.byIcon(Icons.delete_outline)));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      expect(find.text('排队之歌'), findsNothing);
      expect(find.text('第二首'), findsOneWidget);

      await f.finishInBody();
    });

    testWidgets('按专辑分组；整组删除先确认、报实账、别组不动', (tester) async {
      // §7.2「按专辑删除」的页面层。同样不 configure（不碰网络）：组、头、
      // 对话框和 removeAlbum 的调用链离线全成立；「连文件删」那条路核心侧
      // 用假 HTTP 钉过（test_download_manager.cpp），这里断言的是没文件时
      // 的报账口径。
      final f = await fixture();
      final repo = DownloadRepository(f.core);
      for (final (remote, title) in [('r1', '歌一'), ('r2', '歌二')]) {
        await repo.enqueue(DownloadRequest(
          sourceId: 'fake',
          remoteId: remote,
          url: deadUrl,
          format: 'mp3',
          title: title,
          artist: '艺术家甲',
          album: '甲专辑',
        ));
      }
      await repo.enqueue(const DownloadRequest(
        sourceId: 'fake',
        remoteId: 'r3',
        url: deadUrl,
        format: 'mp3',
        title: '别组的歌',
        artist: '艺术家乙',
        album: '乙专辑',
      ));
      await pumpPage(tester, f);

      // 两个组头：专辑名 + 艺术家 + 首数。没有已下好的文件 → 不显示占用。
      expect(find.text('甲专辑'), findsOneWidget);
      expect(find.text('乙专辑'), findsOneWidget);
      expect(find.textContaining('艺术家甲 · 2 首'), findsOneWidget);
      expect(find.textContaining('艺术家乙 · 1 首'), findsOneWidget);

      // 每首歌排在自己的组头底下（不是所有组头堆在一起、歌全在后面）。
      double y(String text) => tester.getTopLeft(find.text(text)).dy;
      bool under(String song, String own, String other) {
        final s = y(song), o = y(own), x = y(other);
        return s > o && (x < o || s < x);
      }

      expect(under('歌一', '甲专辑', '乙专辑'), isTrue);
      expect(under('歌二', '甲专辑', '乙专辑'), isTrue);
      expect(under('别组的歌', '乙专辑', '甲专辑'), isTrue);

      // 甲专辑那一行头上的「扫帚」：先从专辑名定位到头（最近的 Row 祖先），
      // 再在头里找按钮——别组也有同款按钮，不能瞎点。
      final headerRow =
          find.ancestor(of: find.text('甲专辑'), matching: find.byType(Row)).first;
      final sweep = find.descendant(
          of: headerRow, matching: find.byTooltip('删除整个专辑（连文件）'));
      expect(sweep, findsOneWidget);

      // 取消一次：什么都不该发生。
      await tester.tap(sweep);
      await tester.pump();
      expect(find.text('删除专辑「甲专辑」？'), findsOneWidget);
      expect(find.textContaining('2 条任务记录'), findsOneWidget);
      await tester.tap(find.text('取消'));
      await tester.pump();
      expect(find.text('删除专辑「甲专辑」？'), findsNothing);
      expect(find.text('歌一'), findsOneWidget);

      // 这次真删。removeAlbum 不发事件，页面操作完自己失效（同 _actions）。
      await tester.tap(sweep);
      await tester.pump();
      await tester.tap(find.text('删除'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      expect(find.text('歌一'), findsNothing);
      expect(find.text('歌二'), findsNothing);
      // 组空了头也收掉；别组毫发无损。
      expect(find.text('甲专辑'), findsNothing);
      expect(find.text('乙专辑'), findsOneWidget);
      expect(find.text('别组的歌'), findsOneWidget);
      // 没删到文件 → 按记录数报账。
      expect(find.textContaining('已移除 2 条任务记录'), findsOneWidget);

      await f.finishInBody();
    });

    testWidgets('失败原因显示在那一行上，可重试', (tester) async {
      // configure 放行 + 死端口：任务跑起来立刻连不上 → download.error。
      // httpAvailable 与否这组都成立（no-curl 构建以 unsupported 失败）。
      final f = await fixture();
      final repo = DownloadRepository(f.core);
      await repo.configure(DownloadSettings(dir: f.sub('Yinxia')));
      await repo.enqueue(const DownloadRequest(
        sourceId: 'fake',
        remoteId: 'dead',
        url: deadUrl,
        format: 'mp3',
        title: '连不上的歌',
        artist: '艺术家',
      ));
      await pumpPage(tester, f);

      expect(
        await waitFor(tester, find.textContaining('失败：')),
        isTrue,
        reason: 'download.error 事件回来后失败原因应该上屏',
      );
      // 失败行给的是「重试」（canResume），不是「继续」。
      expect(find.byTooltip('重试'), findsOneWidget);
      expect(find.byTooltip('继续'), findsNothing);

      await f.finishInBody();
    });

    testWidgets('已保存的曲目：没有任务也列出，可导出、连文件删除', (tester) async {
      // 唱盘页下载的文件没有任务记录，靠 saved-downloads.json 列出来（§7.2
      // 落地注）。账本按生产路径放在数据目录下（appInfoProvider → CoreFixture
      // 的临时目录），这里直接写文件；音频文件在另一个临时目录里。
      final f = await fixture();
      final audioDir = Directory.systemTemp.createTempSync('yinxia_saved_src_');
      final out = Directory.systemTemp.createTempSync('yinxia_saved_out_');
      final audio = File('${audioDir.path}${Platform.pathSeparator}歌.mp3')
        ..writeAsBytesSync([1, 2, 3]);
      addTearDown(() {
        try {
          audioDir.deleteSync(recursive: true);
          out.deleteSync(recursive: true);
        } on FileSystemException {
          // systemTemp 自己会清。
        }
      });
      File(f.sub('saved-downloads.json')).writeAsStringSync(jsonEncode({
        'items': [
          SavedDownload(
            trackId: 'a',
            rootId: 'r',
            title: '存下的歌',
            artist: '甲',
            album: '乙',
            path: audio.path,
            bytes: 3,
            savedAt: 0,
          ).toJson(),
          SavedDownload(
            trackId: 'b',
            rootId: 'r',
            title: '不在的歌',
            artist: '',
            album: '',
            path: '${audioDir.path}${Platform.pathSeparator}没了.mp3',
            bytes: 3,
            savedAt: 0,
          ).toJson(),
        ],
      }));
      await pumpPage(tester, f, extra: [
        albumExportTargetProvider
            .overrideWithValue(() async => DirectoryExportTarget(out.path)),
      ]);

      // 没有任务时不显示空状态，而是这一节；文件不在了的行要说清楚。
      expect(find.text('已保存的曲目'), findsOneWidget);
      expect(find.textContaining('唱盘页下载 · 2 首 · 6 B'), findsOneWidget);
      expect(find.text('存下的歌'), findsOneWidget);
      expect(find.text('甲 · 3 B'), findsOneWidget);
      expect(find.text('不在的歌'), findsOneWidget);
      expect(find.text('文件不在了'), findsOneWidget);
      expect(find.text('没有下载任务'), findsNothing);

      Finder rowOf(String title) =>
          find.ancestor(of: find.text(title), matching: find.byType(ListTile));
      Finder inRow(String title, Finder icon) =>
          find.descendant(of: rowOf(title), matching: icon);

      /// 导出要碰真文件：续体排在真事件循环上，得在 runAsync 里点（§7.1
      /// 落地注），回来再 pump 送帧。上一条报账要先播完退场动画（250 ms）
      /// 结果才上屏，所以多走一小段时间。
      Future<void> tapForReal(Finder finder) async {
        await tester.runAsync(() async {
          await tester.tap(finder);
          await Future<void>.delayed(const Duration(milliseconds: 300));
        });
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        // 导出那套是在真事件循环上给 SnackBar 的退场动画挂了回调的；动画
        // 由上面两帧送完，回调本身排在真事件循环的微任务里，得再转一圈
        // 才会跑。不转的话它们留到测试收尾之后才执行，撞上框架里的
        // assert(mounted)。
        await tester.runAsync(() => Future<void>.delayed(Duration.zero));
      }

      // 节头的导出是整节：在的那首拷过去，不在的那首记失败，两边都报。
      final headerRow = find
          .ancestor(of: find.text('已保存的曲目'), matching: find.byType(Row))
          .first;
      await tapForReal(find.descendant(
          of: headerRow,
          matching: find.byIcon(Icons.drive_file_move_outlined)));
      expect(find.textContaining('已导出 1 首到'), findsOneWidget);
      expect(find.textContaining('1 首失败（源文件不在了'), findsOneWidget);
      final exported =
          File('${out.path}${Platform.pathSeparator}甲${Platform.pathSeparator}乙'
              '${Platform.pathSeparator}歌.mp3');
      expect(exported.existsSync(), isTrue);

      // 单首再导一次：同名同大小已在目标里，不产生副本。
      await tapForReal(
          inRow('存下的歌', find.byIcon(Icons.drive_file_move_outlined)));
      expect(find.textContaining('1 首已在目标里'), findsOneWidget);
      expect(exported.parent.listSync().whereType<File>(), hasLength(1));

      /// SnackBar 是排队的：让当前这条超时退场，否则下一条提示排在它后面
      /// 看不见（导出那套自己会清场，删除的提示不抢位）。超时计时器是在
      /// 入场动画 completed 那一帧的 build 里才建的，所以要先把入场送完，
      /// 再让 4 秒在假时钟里流逝，最后送走退场动画。
      Future<void> letSnackBarGo() async {
        await tester.pump(const Duration(milliseconds: 300));
        await tester.pump(const Duration(seconds: 5));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
      }

      await letSnackBarGo();

      // 删「文件不在了」的那首：只销账。
      await tester.tap(inRow('不在的歌', find.byIcon(Icons.delete_outline)));
      await tester.pump();
      expect(find.text('删除「不在的歌」？'), findsOneWidget);
      expect(find.textContaining('文件已不在，只移除这条记录'), findsOneWidget);
      await tester.tap(find.text('删除'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      expect(find.text('不在的歌'), findsNothing);
      expect(find.textContaining('已删除「不在的歌」'), findsOneWidget);
      expect(find.textContaining('唱盘页下载 · 1 首 · 3 B'), findsOneWidget);

      await letSnackBarGo();

      // 删在的那首：连文件一起。取消一次什么都不发生。
      await tester.tap(inRow('存下的歌', find.byIcon(Icons.delete_outline)));
      await tester.pump();
      expect(find.textContaining('将删除已下载的文件（约 3 B）'), findsOneWidget);
      await tester.tap(find.text('取消'));
      await tester.pump();
      expect(audio.existsSync(), isTrue);
      await tester.tap(inRow('存下的歌', find.byIcon(Icons.delete_outline)));
      await tester.pump();
      await tester.tap(find.text('删除'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      expect(audio.existsSync(), isFalse);
      // 账也销了，节收掉，回到空状态。
      final ledger =
          jsonDecode(File(f.sub('saved-downloads.json')).readAsStringSync())
              as Map;
      expect(ledger['items'], isEmpty);
      expect(find.text('已保存的曲目'), findsNothing);
      expect(find.text('没有下载任务'), findsOneWidget);
      expect(find.textContaining('已删除「存下的歌」'), findsOneWidget);

      // 让最后这条提示走完（真机上 4 秒后自己退场），别把排队中的动画留给
      // 测试收尾。
      await letSnackBarGo();
      expect(find.byType(SnackBar), findsNothing);

      await f.finishInBody();
    });
  });
}
