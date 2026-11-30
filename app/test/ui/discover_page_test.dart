// §10.2 的 M5 发现页用例。曲源是纯 Dart HTTP（§6.4），所以前三条不碰
// 核心库：JamendoSource 挂假 HTTP（和 jamendo_source_test 的 FakeHttp 同
// 一个思路，一个字节真实流量都不产生）。最后一条点下载要真 download.*，
// 对着真 DLL 跑，没有就跳过。
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'package:yinxia/features/discover/data/jamendo_source.dart';
import 'package:yinxia/features/discover/data/source_http.dart';
import 'package:yinxia/features/discover/providers.dart';
import 'package:yinxia/features/downloads/data/download_repository.dart';
import 'package:yinxia/features/library/providers.dart';
import 'package:yinxia/platform/android_storage.dart';
import 'package:yinxia/ui/discover/discover_page.dart';

import '../core_test_util.dart';
import '../fake_player.dart';

/// 假源端：按序吐预设的响应。发现页一轮就是一两条请求，脚本够用。
class FakeHttp implements SourceHttpClient {
  FakeHttp(this._script);

  final List<Object> _script;

  @override
  Future<SourceHttpResponse> get(Uri url,
      {Map<String, String>? headers}) async {
    final next = _script.removeAt(0);
    if (next is SourceHttpResponse) return next;
    throw next;
  }
}

String jamendoBody({String results = '[]', int? count}) =>
    '{"headers":{"status":"success"${count != null ? ',"results_fullcount":$count' : ''}},'
    '"results":$results}';

/// results 数组：track 常量是裸对象（不带 []），几首拼几首。
String tracks(String a, [String? b]) => '[$a${b == null ? '' : ',$b'}]';

/// 可下载的一条（§13.2 的字段全给）。
const downloadableTrack = '''
  {
    "id": "12345",
    "name": "Sunset Drive",
    "artist_name": "Luna & The Sky",
    "album_name": "Nightfall",
    "duration": 215,
    "image": "https://img.example/12345.jpeg",
    "audio": "https://audio.example/stream/12345.mp3",
    "audiodownload": "https://audio.example/dl/12345.mp3",
    "audiodownload_allowed": true,
    "license_ccurl": "https://creativecommons.org/licenses/by-nc-nd/4.0/",
    "shareurl": "https://www.jamendo.com/track/12345"
  }
''';

/// 不可下载的一条：audiodownload_allowed=false（§13.2 的置灰场景）。
const notDownloadableTrack = '''
  {
    "id": "67890",
    "name": "Rain on Tin",
    "artist_name": "Another Band",
    "album_name": "Demos",
    "duration": 100,
    "audio": "https://audio.example/stream/67890.mp3",
    "audiodownload_allowed": false,
    "license_ccurl": "https://creativecommons.org/licenses/by/3.0/",
    "shareurl": "https://www.jamendo.com/track/67890"
  }
''';

/// 搜索才会出的第三条，用来证明结果真的换了。
const searchOnlyTrack = '''
  {
    "id": "999",
    "name": "Nightfall Beat",
    "artist_name": "Luna & The Sky",
    "album_name": "Nightfall",
    "duration": 180,
    "audio": "https://audio.example/stream/999.mp3",
    "audiodownload": "https://audio.example/dl/999.mp3",
    "audiodownload_allowed": true,
    "license_ccurl": "https://creativecommons.org/licenses/by/4.0/",
    "shareurl": "https://www.jamendo.com/track/999"
  }
''';

JamendoSource makeSource(SourceHttpClient http, {String clientId = 'test-client-id'}) =>
    JamendoSource(http: http, clientId: clientId, appVersion: '9.9.9');

Future<void> pumpPage(WidgetTester tester, MusicSourceOverride overrides) async {
  await tester.pumpWidget(ProviderScope(
    overrides: overrides.all,
    // 同 downloads_page_test：Material 祖先由外层 Scaffold 提供。
    child: const MaterialApp(home: Scaffold(body: DiscoverPage())),
  ));
  await tester.pumpAndSettle(const Duration(milliseconds: 100));
}

/// 每条用例要 override 的东西。曲源总是要换；核心只在下载那条里要。
class MusicSourceOverride {
  /// [player] 缺省给一个普通假播放器——页面引用了 playerServiceProvider，
  /// 不 override 会去构造真 media_kit Player（测试里起不来）。
  MusicSourceOverride(this.source,
      [this.core, FakePlayer? player, this.metered = false])
      : player = player ?? FakePlayer();

  final JamendoSource source;
  final CoreFixture? core;
  final FakePlayer player;

  /// 当前网络是不是计费网络（§18.9 仅 Wi-Fi 下载的判据）。
  final bool metered;

  List<Override> get all => [
        musicSourceProvider.overrideWithValue(source),
        if (core != null) coreClientProvider.overrideWithValue(core!.core),
        meteredNetworkProvider.overrideWithValue(() async => metered),
        ...player.overrides,
      ];
}

void main() {
  testWidgets('推荐流直接渲染：许可跟着行走，不可下载的置灰', (tester) async {
    final http = FakeHttp([
      SourceHttpResponse(
          status: 200,
          body: jamendoBody(results: tracks(downloadableTrack, notDownloadableTrack))),
    ]);
    await pumpPage(tester, MusicSourceOverride(makeSource(http)));

    expect(find.text('Sunset Drive'), findsOneWidget);
    expect(find.text('Rain on Tin'), findsOneWidget);
    // FR-2.2：许可必须展示（license_ccurl → 人话简称）。
    expect(find.textContaining('CC BY-NC-ND 4.0'), findsOneWidget);
    expect(find.textContaining('CC BY 3.0'), findsOneWidget);
    // 试听按钮已接 playStream（M3）。
    expect(find.byTooltip('试听'), findsNWidgets(2));
    // §13.2：不可下载的置灰并说明仅可试听。
    expect(find.byTooltip('该曲目不提供下载，仅可试听'), findsOneWidget);
    // 可下载的那条用实心图标。
    expect(find.byIcon(Icons.download), findsOneWidget);
  });

  testWidgets('搜索换结果，清空搜索词回到推荐流', (tester) async {
    // 三次请求按序：打开页面 browse → 搜 nightfall → 清空回 browse（缓存
    // 命中，不再发）。search 带上 results_fullcount，翻页判据有得算。
    final http = FakeHttp([
      SourceHttpResponse(status: 200, body: jamendoBody(results: tracks(downloadableTrack))),
      SourceHttpResponse(
          status: 200, body: jamendoBody(results: tracks(searchOnlyTrack), count: 1)),
    ]);
    await pumpPage(tester, MusicSourceOverride(makeSource(http)));
    expect(find.text('Sunset Drive'), findsOneWidget);

    await tester.enterText(find.byType(TextField), 'nightfall');
    await tester.pump(const Duration(milliseconds: 300)); // 防抖到点
    await tester.pumpAndSettle(const Duration(milliseconds: 100));
    expect(find.text('Nightfall Beat'), findsOneWidget);
    expect(find.text('Sunset Drive'), findsNothing);

    // 清空 = 退出搜索：browse 的 2 分钟缓存还在，结果原样回来。
    await tester.enterText(find.byType(TextField), '');
    await tester.pump(const Duration(milliseconds: 300));
    await tester.pumpAndSettle(const Duration(milliseconds: 100));
    expect(find.text('Sunset Drive'), findsOneWidget);
    expect(find.text('Nightfall Beat'), findsNothing);
  });

  testWidgets('点试听：流地址交给播放器（playStream）', (tester) async {
    final http = FakeHttp([
      SourceHttpResponse(
          status: 200,
          body: jamendoBody(results: tracks(downloadableTrack))),
    ]);
    final player = FakePlayer();
    await pumpPage(tester, MusicSourceOverride(makeSource(http), null, player));

    await tester.tap(find.byTooltip('试听').first);
    await tester.pumpAndSettle(const Duration(milliseconds: 100));

    // playStream 不走队列/历史，只把流地址交给后端（§6.4）。
    expect(player.backend.opened, ['https://audio.example/stream/12345.mp3']);
  });

  testWidgets('风格标签切换走 browse，搜索框跟着清', (tester) async {
    final http = FakeHttp([
      // 打开页面（无 tag）→ 摇滚（tag=rock）。
      SourceHttpResponse(status: 200, body: jamendoBody(results: tracks(downloadableTrack))),
      SourceHttpResponse(status: 200, body: jamendoBody(results: tracks(searchOnlyTrack))),
    ]);
    await pumpPage(tester, MusicSourceOverride(makeSource(http)));

    await tester.tap(find.text('摇滚'));
    await tester.pumpAndSettle(const Duration(milliseconds: 100));
    expect(find.text('Nightfall Beat'), findsOneWidget);
    expect(find.text('Sunset Drive'), findsNothing);
  });

  testWidgets('clientId 没配：整块不展示，给指引', (tester) async {
    final http = FakeHttp([]);
    await pumpPage(tester, MusicSourceOverride(makeSource(http, clientId: '')));

    expect(find.text('在线曲库还没配置'), findsOneWidget);
    // 不是报错态：搜索框都不该出现。
    expect(find.byType(TextField), findsNothing);
  });

  testWidgets('仅 Wi-Fi 下载（缺省开）+ 计费网络：先拦下，给「仍要下载」', (tester) async {
    final http = FakeHttp([
      SourceHttpResponse(status: 200, body: jamendoBody(results: tracks(downloadableTrack))),
    ]);
    // 不挂核心：被拦下就不该走到下载仓库那一步。
    await pumpPage(
        tester, MusicSourceOverride(makeSource(http), null, null, true));

    await tester.tap(find.byIcon(Icons.download));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));

    expect(find.textContaining('仅 Wi-Fi 下载'), findsOneWidget);
    expect(find.text('仍要下载'), findsOneWidget);
    expect(find.textContaining('已加入下载队列'), findsNothing);
  });

  group('点下载',
      skip: coreLibraryAvailable
          ? null
          : kNoCoreLibraryReason, () {
    testWidgets('计费网络下点「仍要下载」：这一次照常入队', (tester) async {
      final f = await CoreFixture.open(registerTeardown: false);
      final http = FakeHttp([
        SourceHttpResponse(status: 200, body: jamendoBody(results: tracks(downloadableTrack))),
      ]);
      await pumpPage(tester, MusicSourceOverride(makeSource(http), f, null, true));

      await tester.tap(find.byIcon(Icons.download));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      await tester.tap(find.text('仍要下载'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));

      expect(await DownloadRepository(f.core).list(), hasLength(1));
      await f.finishInBody();
    });
    testWidgets('resolveDownload → 入队 → snackbar，队列里能查到', (tester) async {
      final f = await CoreFixture.open(registerTeardown: false);
      final http = FakeHttp([
        SourceHttpResponse(status: 200, body: jamendoBody(results: tracks(downloadableTrack))),
      ]);
      await pumpPage(tester, MusicSourceOverride(makeSource(http), f));

      await tester.tap(find.byIcon(Icons.download));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));

      expect(find.textContaining('已加入下载队列：Sunset Drive'), findsOneWidget);

      // 队列真有这一条：sourceId/remoteId/许可都按 DownloadRequest 带进去了。
      final rows = await DownloadRepository(f.core).list();
      expect(rows, hasLength(1));
      final task = rows.single;
      expect(task.sourceId, 'jamendo');
      expect(task.remoteId, '12345');
      expect(task.title, 'Sunset Drive');
      expect(task.license, 'https://creativecommons.org/licenses/by-nc-nd/4.0/');
      expect(task.pageUrl, 'https://www.jamendo.com/track/12345');

      await f.finishInBody();
    });
  });
}
