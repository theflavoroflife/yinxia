import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:yinxia/core/cloud/cloud_mode.dart';
import 'package:yinxia/core/cloud/drive_web_api.dart';
import 'package:yinxia/core/cloud/drive_web_core_client.dart';
import 'package:yinxia/core/cloud/yxs_codec.dart';
import 'package:yinxia/core/ffi/core_methods.dart';
import 'package:yinxia/core/models/library.dart';
import 'package:yinxia/core/models/track.dart';
import 'package:yinxia/features/library/data/library_repository.dart'
    show dailyRandomSeed, dailyShuffleKey;
import 'package:yinxia/features/sync/mailbox_catalog.dart';

import 'yxs_codec_test.dart' show FakeCloudCrypto;

class _FakeNode {
  _FakeNode({
    required this.id,
    required this.name,
    required this.parentId,
    required this.space,
    required this.mimeType,
    Uint8List? content,
  }) : content = content ?? Uint8List(0);

  final String id;
  final String name;
  final String parentId;
  final String space;
  final String mimeType;
  Uint8List content;
  int modifiedMs = 1700000000000;
}

/// 内存 Google Drive v3 + LRCLIB 假服务器，覆写 DriveWebApi 用到的所有端点。
class _FakeCloudHttp implements CloudHttpClient {
  final Map<String, _FakeNode> nodes = {};
  Map<String, dynamic>? lrclibResponse;
  int _seq = 1;

  String addFolder(String parentId, String name,
      {String space = 'appDataFolder', String? id}) {
    final nid = id ?? 'f${_seq++}';
    nodes[nid] = _FakeNode(
      id: nid,
      name: name,
      parentId: parentId,
      space: space,
      mimeType: DriveFileEntry.folderMime,
    );
    return nid;
  }

  String addFile(String parentId, String name, Uint8List content,
      {String space = 'appDataFolder', String? id}) {
    final nid = id ?? 'file${_seq++}';
    nodes[nid] = _FakeNode(
      id: nid,
      name: name,
      parentId: parentId,
      space: space,
      mimeType: 'application/octet-stream',
      content: content,
    );
    return nid;
  }

  @override
  Future<CloudHttpResponse> request(
    String method,
    Uri uri, {
    Map<String, String> headers = const <String, String>{},
    Uint8List? bodyBytes,
  }) async {
    if (uri.host == 'lrclib.net') {
      if (lrclibResponse == null) {
        return CloudHttpResponse(status: 404, bodyBytes: Uint8List(0));
      }
      return CloudHttpResponse(
        status: 200,
        bodyBytes: Uint8List.fromList(utf8.encode(jsonEncode(lrclibResponse))),
      );
    }

    // 0. 删除文件 DELETE /drive/v3/files/<id>
    if (method == 'DELETE' && uri.path.startsWith('/drive/v3/files/')) {
      final id =
          Uri.decodeComponent(uri.path.substring('/drive/v3/files/'.length));
      final removed = nodes.remove(id);
      return CloudHttpResponse(
        status: removed == null ? 404 : 204,
        bodyBytes: Uint8List(0),
      );
    }

    // 1. 下载文件内容 GET /drive/v3/files/<id>?alt=media
    if (method == 'GET' &&
        uri.path.startsWith('/drive/v3/files/') &&
        uri.queryParameters['alt'] == 'media') {
      final id =
          Uri.decodeComponent(uri.path.substring('/drive/v3/files/'.length));
      final node = nodes[id];
      if (node == null) {
        return CloudHttpResponse(status: 404, bodyBytes: Uint8List(0));
      }
      return CloudHttpResponse(status: 200, bodyBytes: node.content);
    }

    // 2. 列目录 / 查子项 GET /drive/v3/files
    if (method == 'GET' && uri.path == '/drive/v3/files') {
      final q = uri.queryParameters['q'] ?? '';
      final space = uri.queryParameters['spaces'] ?? 'drive';
      final parentMatch = RegExp(r"'([^']+)' in parents").firstMatch(q);
      final nameMatch = RegExp(r"and name='([^']+)'").firstMatch(q);
      final folderOnly = q.contains("mimeType='${DriveFileEntry.folderMime}'");
      final parentId = parentMatch?.group(1) ?? '';
      final wantedName = nameMatch?.group(1);
      final matched = [
        for (final n in nodes.values)
          if (n.space == space &&
              n.parentId == parentId &&
              (wantedName == null || n.name == wantedName) &&
              (!folderOnly || n.mimeType == DriveFileEntry.folderMime))
            {
              'id': n.id,
              'name': n.name,
              'mimeType': n.mimeType,
              'size': '${n.content.length}',
              'modifiedTime':
                  DateTime.fromMillisecondsSinceEpoch(n.modifiedMs, isUtc: true)
                      .toIso8601String(),
            },
      ];
      return CloudHttpResponse(
        status: 200,
        bodyBytes:
            Uint8List.fromList(utf8.encode(jsonEncode({'files': matched}))),
      );
    }

    // 3. 建文件夹 POST /drive/v3/files
    if (method == 'POST' && uri.path == '/drive/v3/files') {
      final body = jsonDecode(utf8.decode(bodyBytes!)) as Map<String, dynamic>;
      final parents = (body['parents'] as List).cast<String>();
      final id = addFolder(parents.first, body['name'] as String,
          space: 'appDataFolder');
      return CloudHttpResponse(
        status: 200,
        bodyBytes: Uint8List.fromList(utf8.encode(jsonEncode({'id': id}))),
      );
    }

    // 4. 新建文件 POST /upload/drive/v3/files?uploadType=multipart
    if (method == 'POST' && uri.path == '/upload/drive/v3/files') {
      final raw = bodyBytes!;
      final rawStr = latin1.decode(raw);
      final parts = rawStr.split('--yinxia_web_upload_boundary_24');
      final metaPart = parts[1];
      final metaJson = jsonDecode(
              metaPart.substring(metaPart.indexOf('\r\n\r\n') + 4).trim())
          as Map<String, dynamic>;
      final contentPart = parts[2];
      final contentStart = contentPart.indexOf('\r\n\r\n') + 4;
      final contentEnd = contentPart.endsWith('\r\n')
          ? contentPart.length - 2
          : contentPart.length;
      final dataBytes = Uint8List.fromList(
          latin1.encode(contentPart.substring(contentStart, contentEnd)));
      final parents = (metaJson['parents'] as List).cast<String>();
      final id = addFile(parents.first, metaJson['name'] as String, dataBytes,
          space: 'appDataFolder');
      return CloudHttpResponse(
        status: 200,
        bodyBytes: Uint8List.fromList(utf8.encode(jsonEncode({'id': id}))),
      );
    }

    // 5. 覆盖文件 PATCH /upload/drive/v3/files/<id>?uploadType=media
    if (method == 'PATCH' && uri.path.startsWith('/upload/drive/v3/files/')) {
      final id = Uri.decodeComponent(
          uri.path.substring('/upload/drive/v3/files/'.length));
      final node = nodes[id];
      if (node == null) {
        return CloudHttpResponse(status: 404, bodyBytes: Uint8List(0));
      }
      node.content = Uint8List.fromList(bodyBytes!);
      node.modifiedMs += 1000;
      return CloudHttpResponse(
        status: 200,
        bodyBytes: Uint8List.fromList(utf8.encode(jsonEncode({'id': id}))),
      );
    }

    return CloudHttpResponse(status: 404, bodyBytes: Uint8List(0));
  }
}

Track _sampleTrack({
  required String id,
  required String title,
  required String path,
  required String locator,
}) =>
    Track(
      id: id,
      rootId: 'root-gd-1',
      path: path,
      locator: locator,
      contentId: null,
      title: title,
      artist: '周杰伦',
      album: '叶惠美',
      albumArtist: '周杰伦',
      trackNo: 1,
      discNo: 1,
      year: 2003,
      genre: 'Pop',
      durationMs: 269000,
      bitrate: 900,
      sampleRate: 44100,
      channels: 2,
      format: 'flac',
      size: 25000000,
      mtime: 1700000000,
      coverId: null,
      sourceId: null,
      remoteId: null,
      addedAt: 1700000000,
      rev: 1,
      updatedAt: 1700000000,
      deletedAt: null,
    );

void main() {
  test('shouldStartCloudMode 按查询参数、github.io 主机名与本地记录判定', () {
    expect(
      shouldStartCloudMode(Uri.parse('https://alice.github.io/yinxia/'),
          buildDefault: false),
      isTrue,
    );
    expect(
      shouldStartCloudMode(
          Uri.parse('https://alice.github.io/yinxia/?mode=local'),
          buildDefault: true),
      isFalse,
    );
    expect(
      shouldStartCloudMode(Uri.parse('http://192.168.1.5:8730/'),
          buildDefault: false),
      isFalse,
    );
    expect(
      shouldStartCloudMode(Uri.parse('http://192.168.1.5:8730/?mode=drive'),
          buildDefault: false),
      isTrue,
    );
    expect(
      shouldStartCloudMode(Uri.parse('https://music.example.com/'),
          buildDefault: false, savedMode: 'drive'),
      isTrue,
    );
  });

  test('DriveWebCoreClient 端到端：读 catalog.yxs + 投递箱合并 + 写操作回推 + 歌词', () async {
    final http = _FakeCloudHttp();
    final crypto = FakeCloudCrypto();
    final key = Uint8List.fromList(List.generate(32, (i) => i + 1));
    const libId = 'lib-cloud-1';

    // 在假 Drive 上放好桌面端发出来的 catalog.yxs 和 seg-1.yxs
    final syncDir = http.addFolder('appDataFolder', 'yinxia-sync');
    final v1Dir = http.addFolder(syncDir, 'v1');
    final libDir = http.addFolder(v1Dir, 'lib-$libId');
    final devsDir = http.addFolder(libDir, 'devices');
    final pcDir = http.addFolder(devsDir, 'pc-1');

    final t1 = _sampleTrack(
      id: 't-1',
      title: '晴天',
      path: 'Jay/YeHuiMei/01.flac',
      locator: 'gd-file-1',
    );
    final t2 = _sampleTrack(
      id: 't-2',
      title: '以父之名',
      path: 'Jay/YeHuiMei/02.flac',
      locator: 'gd-file-2',
    );
    final cat = encodeDriveCatalog(
      roots: const [
        LibraryRoot(
          id: 'root-gd-1',
          path: 'gdrive://folder/gd-root-folder',
          enabled: true,
          addedAt: 1000,
          trackCount: 2,
          kind: 'gdrive',
          displayName: '我的云盘音乐',
          locator: 'gd-root-folder',
        ),
      ],
      tracks: [t1, t2],
      updatedAtMs: 1700000000000,
    );
    final sealedCat = await sealMetaYxs(
      crypto,
      key: key,
      libraryId: libId,
      author: 'pc-1',
      fileName: 'catalog.yxs',
      kind: 'catalog',
      appVersion: '0.3.0',
      nowMs: 1700000000000,
      body: cat.body,
    );
    http.addFile(pcDir, 'catalog.yxs', sealedCat);

    final pcSeg = await buildSegmentYxs(
      crypto,
      key: key,
      libraryId: libId,
      author: 'pc-1',
      appVersion: '0.3.0',
      nowMs: 1700000001000,
      from: 1,
      to: 2,
      changes: [
        {
          'seq': 1,
          'entity': 'favorites',
          'entityId': 't-1',
          'op': 'upsert',
          'rev': 1,
          'updatedAt': 1700000001000,
          'deviceId': 'pc-1',
          'payload': {
            'trackRef': 'root:root-gd-1:Jay/YeHuiMei/01.flac',
            'addedAt': 1700000001000,
            'track': {
              'rootId': 'root-gd-1',
              'path': 'Jay/YeHuiMei/01.flac',
              'title': '晴天',
              'album': '叶惠美',
              'albumArtist': '周杰伦',
              'durationMs': 269000,
            },
          },
        },
        {
          'seq': 2,
          'entity': 'playlists',
          'entityId': 'pl-pc',
          'op': 'upsert',
          'rev': 1,
          'updatedAt': 1700000001000,
          'deviceId': 'pc-1',
          'payload': {'name': '开车听', 'sortKey': 'V', 'createdAt': 1000},
        },
      ],
    );
    http.addFile(pcDir, pcSeg.name, pcSeg.data);

    // 放一份同目录的 01.lrc 在 Drive 音乐文件夹里，另配一条 LRCLIB 给 02.flac
    final jayDir = http.addFolder('gd-root-folder', 'Jay', space: 'drive');
    final albumDir = http.addFolder(jayDir, 'YeHuiMei', space: 'drive');
    http.addFile(
      albumDir,
      '01.lrc',
      Uint8List.fromList(utf8.encode('[00:05.00]故事的小黄花')),
      space: 'drive',
    );
    http.lrclibResponse = {'syncedLyrics': '[00:03.00]微凉的晨露'};

    final drive = DriveWebApi(
      http: http,
      accessToken: ({bool forceRefresh = false}) async => 'tok',
    );
    final webA = DriveWebCoreClient(
      drive: drive,
      http: http,
      crypto: crypto,
      syncKey: key,
      libraryId: libId,
      deviceId: 'web-a',
      flushDebounce: const Duration(hours: 1),
    );

    await webA.syncFromDrive();
    expect(webA.fileIdOf('t-1'), 'gd-file-1');

    // 查询曲目、搜索、专辑、收藏、歌单
    final tracksRes = await webA.call(CoreMethods.libraryTracksQuery, {
      'filter': {'search': '晴天'},
    });
    expect(tracksRes['total'], 1);
    final favs = await webA.call(CoreMethods.favoriteList);
    expect((favs['items'] as List).length, 1);
    final pls = await webA.call(CoreMethods.playlistList);
    expect((pls['items'] as List).first['name'], '开车听');

    // 歌词：01 命中 Drive 同目录 .lrc，02 兜底 LRCLIB
    final lrc1 = await webA.lyrics('t-1');
    expect(lrc1?.source, 'sidecar');
    expect(lrc1?.lines.first.text, '故事的小黄花');
    final lrc2 = await webA.lyrics('t-2');
    expect(lrc2?.source, 'online');
    expect(lrc2?.lines.first.text, '微凉的晨露');

    // 在网页上收藏 t-2、建新歌单并加歌、推送回 Drive
    await webA.call(CoreMethods.favoriteSet, {'trackId': 't-2', 'value': true});
    final created =
        await webA.call(CoreMethods.playlistCreate, {'name': '网页新建'});
    final newPlId = created['id'] as String;
    await webA.call(CoreMethods.playlistAddItems, {
      'id': newPlId,
      'trackIds': ['t-2'],
    });
    await webA.flushChanges();

    // 第二台浏览器 web-b 同步后应当看到 web-a 的修改
    final webB = DriveWebCoreClient(
      drive: DriveWebApi(
        http: http,
        accessToken: ({bool forceRefresh = false}) async => 'tok',
      ),
      http: http,
      crypto: crypto,
      syncKey: key,
      libraryId: libId,
      deviceId: 'web-b',
      flushDebounce: const Duration(hours: 1),
    );
    await webB.syncFromDrive();
    final bFavs = await webB.call(CoreMethods.favoriteList);
    expect((bFavs['items'] as List).length, 2);
    final bPls = await webB.call(CoreMethods.playlistList);
    expect(
      (bPls['items'] as List).map((e) => e['name']).toSet(),
      containsAll(['开车听', '网页新建']),
    );
    final bItems = await webB.call(CoreMethods.playlistItems, {'id': newPlId});
    expect((bItems['items'] as List).length, 1);
    expect((bItems['items'] as List).first['trackId'], 't-2');

    await webA.dispose();
    await webB.dispose();
  });

  test('本浏览器积累多个零散分段时自动后台压缩成单个 snap-*.yxs 并清理旧分段', () async {
    final crypto = FakeCloudCrypto();
    final key = Uint8List.fromList(List.generate(32, (i) => i + 11));
    final http = _FakeCloudHttp();
    const libId = 'lib-compact';

    final home = http.addFolder('appDataFolder', 'yinxia-sync');
    final v1 = http.addFolder(home, 'v1');
    final libDir = http.addFolder(v1, 'lib-$libId');
    final devDir = http.addFolder(libDir, 'devices');
    final webDir = http.addFolder(devDir, 'web-me');

    // 模拟积累的 4 个零散分段（对同一个歌单连续改名）
    for (var i = 1; i <= 4; i++) {
      final seg = await buildSegmentYxs(
        crypto,
        key: key,
        libraryId: libId,
        author: 'web-me',
        appVersion: '0.3.0',
        nowMs: 1700000000000 + i * 5000,
        from: i,
        to: i,
        changes: [
          {
            'seq': i,
            'entity': 'playlists',
            'entityId': 'pl-1',
            'op': 'upsert',
            'rev': i,
            'updatedAt': 1700000000000 + i * 5000,
            'deviceId': 'web-me',
            'payload': {'name': '歌单第 $i 版', 'sortKey': 'V', 'createdAt': 1000},
          },
        ],
      );
      http.addFile(webDir, seg.name, seg.data);
    }

    final client = DriveWebCoreClient(
      drive: DriveWebApi(
        http: http,
        accessToken: ({bool forceRefresh = false}) async => 'tok',
      ),
      http: http,
      crypto: crypto,
      syncKey: key,
      libraryId: libId,
      deviceId: 'web-me',
      compactSegmentThreshold: 4,
    );

    await client.syncFromDrive();
    // 等后台压缩任务跑完。
    await Future<void>.delayed(const Duration(milliseconds: 50));

    final remainingNames = [
      for (final n in http.nodes.values)
        if (n.parentId == webDir) n.name,
    ];
    expect(remainingNames, ['snap-000000000004.yxs']);

    // 再次从零同步：只读 1 个快照即可恢复最新版本。
    final client2 = DriveWebCoreClient(
      drive: DriveWebApi(
        http: http,
        accessToken: ({bool forceRefresh = false}) async => 'tok',
      ),
      http: http,
      crypto: crypto,
      syncKey: key,
      libraryId: libId,
      deviceId: 'web-me',
    );
    await client2.syncFromDrive();
    final pls = await client2.call(CoreMethods.playlistList);
    expect((pls['items'] as List).single['name'], '歌单第 4 版');

    await client2.dispose();
    await client.dispose();
  });

  test('exportLocalCache / loadLocalCache 零请求恢复曲库与收藏，且跳过未变更的 catalog.yxs',
      () async {
    final crypto = FakeCloudCrypto();
    final key = Uint8List.fromList(List.generate(32, (i) => i + 21));
    final http = _FakeCloudHttp();
    const libId = 'lib-cache';

    final home = http.addFolder('appDataFolder', 'yinxia-sync');
    final v1 = http.addFolder(home, 'v1');
    final libDir = http.addFolder(v1, 'lib-$libId');
    final devDir = http.addFolder(libDir, 'devices');
    final pcDir = http.addFolder(devDir, 'pc-1');

    final t1 = _sampleTrack(
      id: 't-1',
      title: '缓存秒开测试',
      path: 'Artist/01.flac',
      locator: 'gd-file-1',
    );
    final cat = encodeDriveCatalog(
      roots: const [
        LibraryRoot(
          id: 'root-gd-1',
          path: 'gdrive://folder/gd-root',
          enabled: true,
          addedAt: 1000,
          trackCount: 1,
          kind: 'gdrive',
          displayName: 'Drive',
          locator: 'gd-root',
        ),
      ],
      tracks: [t1],
      updatedAtMs: 1700000000000,
    );
    final sealedCat = await sealMetaYxs(
      crypto,
      key: key,
      libraryId: libId,
      author: 'pc-1',
      fileName: 'catalog.yxs',
      kind: 'catalog',
      appVersion: '0.3.0',
      nowMs: 1700000000000,
      body: cat.body,
    );
    http.addFile(pcDir, 'catalog.yxs', sealedCat);

    final c1 = DriveWebCoreClient(
      drive: DriveWebApi(
        http: http,
        accessToken: ({bool forceRefresh = false}) async => 'tok',
      ),
      http: http,
      crypto: crypto,
      syncKey: key,
      libraryId: libId,
      deviceId: 'web-1',
    );
    await c1.syncFromDrive();
    await c1.call(CoreMethods.favoriteSet, {'trackId': 't-1', 'value': true});
    await c1.flushChanges();
    final exported = c1.exportLocalCache();

    // 新建客户端仅靠本地缓存（零网络请求）即可恢复曲目、fileId 和收藏
    final c2 = DriveWebCoreClient(
      drive: DriveWebApi(
        http: http,
        accessToken: ({bool forceRefresh = false}) async => 'tok',
      ),
      http: http,
      crypto: crypto,
      syncKey: key,
      libraryId: libId,
      deviceId: 'web-1',
    );
    expect(c2.loadLocalCache(exported), isTrue);
    expect(c2.store.trackCount, 1);
    expect(c2.fileIdOf('t-1'), 'gd-file-1');
    final favs = await c2.call(CoreMethods.favoriteList);
    expect((favs['items'] as List).length, 1);

    await c2.dispose();
    await c1.dispose();
  });

  test('每日随机排序：当天 0 点种子内顺序固定且分页稳定，跨天自动换顺序', () async {
    final day1 = dailyRandomSeed(DateTime(2026, 12, 15, 16, 30));
    final day1Morning = dailyRandomSeed(DateTime(2026, 12, 15, 0, 5));
    final day2 = dailyRandomSeed(DateTime(2026, 12, 16, 0, 0));
    expect(day1, day1Morning);
    expect(day2, isNot(day1));
    expect(dailyShuffleKey(day1, 'track-a'),
        isNot(dailyShuffleKey(day2, 'track-a')));

    final http = _FakeCloudHttp();
    final crypto = FakeCloudCrypto();
    final key = Uint8List.fromList(List.generate(32, (i) => i + 31));
    const libId = 'lib-rand';
    final home = http.addFolder('appDataFolder', 'yinxia-sync');
    final v1 = http.addFolder(home, 'v1');
    final libDir = http.addFolder(v1, 'lib-$libId');
    final devDir = http.addFolder(libDir, 'devices');
    final pcDir = http.addFolder(devDir, 'pc-1');

    final tracks = [
      for (var i = 0; i < 12; i++)
        _sampleTrack(
          id: 't-${i.toString().padLeft(2, '0')}',
          title: 'Song $i',
          path: 'dir/$i.flac',
          locator: 'gd-$i',
        ),
    ];
    final cat = encodeDriveCatalog(
      roots: const [
        LibraryRoot(
          id: 'root-gd-1',
          path: 'gdrive://folder/gd-root',
          enabled: true,
          addedAt: 1000,
          trackCount: 12,
          kind: 'gdrive',
          displayName: 'Drive',
          locator: 'gd-root',
        ),
      ],
      tracks: tracks,
      updatedAtMs: 1700000000000,
    );
    final sealedCat = await sealMetaYxs(
      crypto,
      key: key,
      libraryId: libId,
      author: 'pc-1',
      fileName: 'catalog.yxs',
      kind: 'catalog',
      appVersion: '0.3.0',
      nowMs: 1700000000000,
      body: cat.body,
    );
    http.addFile(pcDir, 'catalog.yxs', sealedCat);

    final client = DriveWebCoreClient(
      drive: DriveWebApi(
        http: http,
        accessToken: ({bool forceRefresh = false}) async => 'tok',
      ),
      http: http,
      crypto: crypto,
      syncKey: key,
      libraryId: libId,
      deviceId: 'web-1',
    );
    await client.syncFromDrive();

    List<String> idsOf(Map<String, dynamic> res) => [
          for (final item in (res['items'] as List))
            (item as Map<String, dynamic>)['id'] as String,
        ];

    final full1 = idsOf(await client.call(CoreMethods.libraryTracksQuery, {
      'sort': {'field': 'random', 'desc': false, 'seed': day1},
      'offset': 0,
      'limit': 20,
    }));
    final p1 = idsOf(await client.call(CoreMethods.libraryTracksQuery, {
      'sort': {'field': 'random', 'desc': false, 'seed': day1},
      'offset': 0,
      'limit': 5,
    }));
    final p2 = idsOf(await client.call(CoreMethods.libraryTracksQuery, {
      'sort': {'field': 'random', 'desc': false, 'seed': day1},
      'offset': 5,
      'limit': 7,
    }));
    final full2 = idsOf(await client.call(CoreMethods.libraryTracksQuery, {
      'sort': {'field': 'random', 'desc': false, 'seed': day2},
      'offset': 0,
      'limit': 20,
    }));

    expect(full1, hasLength(12));
    expect([...p1, ...p2], full1);
    expect(full2, isNot(full1));
    expect(full2.toSet(), full1.toSet());

    await client.dispose();
  });
}
