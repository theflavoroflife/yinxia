import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:yinxia/core/cloud/cloud_library_store.dart'
    show LocalBrowserTrackInput;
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
  final List<String> rangeRequestedIds = [];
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
      {String space = 'appDataFolder', String? id, int? modifiedMs}) {
    final nid = id ?? 'file${_seq++}';
    final node = _FakeNode(
      id: nid,
      name: name,
      parentId: parentId,
      space: space,
      mimeType: 'application/octet-stream',
      content: content,
    );
    if (modifiedMs != null) {
      node.modifiedMs = modifiedMs;
    }
    nodes[nid] = node;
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
      final rangeHeader = headers['Range'] ?? headers['range'];
      if (rangeHeader != null) {
        final m = RegExp(r'bytes=(\d+)-(\d+)').firstMatch(rangeHeader);
        if (m != null) {
          rangeRequestedIds.add(id);
          final start = int.parse(m.group(1)!);
          final end = int.parse(m.group(2)!);
          if (start >= node.content.length) {
            return CloudHttpResponse(status: 416, bodyBytes: Uint8List(0));
          }
          final clampedEnd =
              end >= node.content.length ? node.content.length - 1 : end;
          return CloudHttpResponse(
            status: 206,
            bodyBytes: node.content.sublist(start, clampedEnd + 1),
          );
        }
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
  String rootId = 'root-gd-1',
  required String title,
  required String path,
  required String locator,
}) =>
    Track(
      id: id,
      rootId: rootId,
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

  test('命中本地缓存（initialCursor > 0）时仍能后台压缩旧快照与零散分段，合并出完整新快照并清理旧文件', () async {
    final crypto = FakeCloudCrypto();
    final key = Uint8List.fromList(List.generate(32, (i) => i + 12));
    final http = _FakeCloudHttp();
    const libId = 'lib-compact-cached';

    final home = http.addFolder('appDataFolder', 'yinxia-sync');
    final v1 = http.addFolder(home, 'v1');
    final libDir = http.addFolder(v1, 'lib-$libId');
    final devDir = http.addFolder(libDir, 'devices');
    final webDir = http.addFolder(devDir, 'web-me');

    // 先放一份历史快照（覆盖 seq 1..2，含两个歌单）。
    final oldSnap = await buildSnapshotYxs(
      crypto,
      key: key,
      libraryId: libId,
      author: 'web-me',
      appVersion: '0.7.2',
      nowMs: 1700000002000,
      upTo: 2,
      changes: [
        {
          'seq': 1,
          'entity': 'playlists',
          'entityId': 'pl-keep',
          'op': 'upsert',
          'rev': 1,
          'updatedAt': 1700000001000,
          'deviceId': 'web-me',
          'payload': {'name': '老快照里的歌单', 'sortKey': 'A', 'createdAt': 1000},
        },
        {
          'seq': 2,
          'entity': 'playlists',
          'entityId': 'pl-edit',
          'op': 'upsert',
          'rev': 1,
          'updatedAt': 1700000002000,
          'deviceId': 'web-me',
          'payload': {'name': '初版歌单', 'sortKey': 'B', 'createdAt': 2000},
        },
      ],
    );
    http.addFile(webDir, oldSnap.name, oldSnap.data);

    // 再叠加 4 个零散分段（seq 3..6），模拟长期缓存后不断增量发布。
    for (var i = 3; i <= 6; i++) {
      final seg = await buildSegmentYxs(
        crypto,
        key: key,
        libraryId: libId,
        author: 'web-me',
        appVersion: '0.7.2',
        nowMs: 1700000000000 + i * 5000,
        from: i,
        to: i,
        changes: [
          {
            'seq': i,
            'entity': 'playlists',
            'entityId': i == 6 ? 'pl-new' : 'pl-edit',
            'op': 'upsert',
            'rev': i,
            'updatedAt': 1700000000000 + i * 5000,
            'deviceId': 'web-me',
            'payload': {
              'name': i == 6 ? '最新新增歌单' : '改名第 $i 版',
              'sortKey': i == 6 ? 'C' : 'B',
              'createdAt': 2000,
            },
          },
        ],
      );
      http.addFile(webDir, seg.name, seg.data);
    }

    // 模拟浏览器从本地缓存恢复后已有游标（initialCursor = 6 > 0）。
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
    client.store.peerCursors['web-me'] = 6;

    await client.syncFromDrive();
    await Future<void>.delayed(const Duration(milliseconds: 50));

    final remainingNames = [
      for (final n in http.nodes.values)
        if (n.parentId == webDir) n.name,
    ];
    expect(remainingNames, ['snap-000000000006.yxs']);

    // 全新设备只拉这 1 个新快照，必须完整包含老快照与后续分段的全部结果。
    final fresh = DriveWebCoreClient(
      drive: DriveWebApi(
        http: http,
        accessToken: ({bool forceRefresh = false}) async => 'tok',
      ),
      http: http,
      crypto: crypto,
      syncKey: key,
      libraryId: libId,
      deviceId: 'web-other',
    );
    await fresh.syncFromDrive();
    final pls = await fresh.call(CoreMethods.playlistList);
    final byId = {
      for (final p in (pls['items'] as List).cast<Map<String, dynamic>>())
        p['id'] as String: p['name'] as String,
    };
    expect(byId, {
      'pl-keep': '老快照里的歌单',
      'pl-edit': '改名第 5 版',
      'pl-new': '最新新增歌单',
    });

    await fresh.dispose();
    await client.dispose();
  });

  test('命中本地缓存的后台压缩遇到分段损坏或读失败时中止，不删任何旧文件', () async {
    final crypto = FakeCloudCrypto();
    final key = Uint8List.fromList(List.generate(32, (i) => i + 13));
    final http = _FakeCloudHttp();
    const libId = 'lib-compact-abort';

    final home = http.addFolder('appDataFolder', 'yinxia-sync');
    final v1 = http.addFolder(home, 'v1');
    final libDir = http.addFolder(v1, 'lib-$libId');
    final devDir = http.addFolder(libDir, 'devices');
    final webDir = http.addFolder(devDir, 'web-me');

    for (var i = 1; i <= 4; i++) {
      final seg = await buildSegmentYxs(
        crypto,
        key: key,
        libraryId: libId,
        author: 'web-me',
        appVersion: '0.7.2',
        nowMs: 1700000000000 + i * 5000,
        from: i,
        to: i,
        changes: [
          {
            'seq': i,
            'entity': 'playlists',
            'entityId': 'pl-$i',
            'op': 'upsert',
            'rev': 1,
            'updatedAt': 1700000000000 + i * 5000,
            'deviceId': 'web-me',
            'payload': {'name': '歌单 $i', 'sortKey': 'A', 'createdAt': 1000},
          },
        ],
      );
      // 故意损坏第 3 段密文，触发读取/校验失败。
      http.addFile(
        webDir,
        seg.name,
        i == 3 ? Uint8List.fromList([0xde, 0xad, 0xbe, 0xef]) : seg.data,
      );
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
    client.store.peerCursors['web-me'] = 4;

    await client.syncFromDrive();
    await Future<void>.delayed(const Duration(milliseconds: 50));

    final remainingNames = [
      for (final n in http.nodes.values)
        if (n.parentId == webDir) n.name,
    ]..sort();
    expect(remainingNames, hasLength(4));
    expect(remainingNames.any((n) => n.startsWith('snap-')), isFalse);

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

  test('免登录本地模式：可离线预览云端缓存、导入本地音频与封面歌词且不污染同步队列', () async {
    final http = _FakeCloudHttp();
    final crypto = FakeCloudCrypto();
    final key = Uint8List.fromList(List.generate(32, (i) => i + 17));
    const libId = 'lib-guest-1';

    // 先由已连接客户端导出一段云端缓存快照。
    final appRoot = http.addFolder('appDataFolder', 'yinxia-sync');
    final v1 = http.addFolder(appRoot, 'v1');
    final libDir = http.addFolder(v1, 'lib-$libId');
    final devDir = http.addFolder(libDir, 'devices');
    final pcDir = http.addFolder(devDir, 'pc-1');
    final cat = encodeDriveCatalog(
      roots: const [
        LibraryRoot(
          id: 'r-gd',
          path: 'Music',
          enabled: true,
          addedAt: 1000,
          trackCount: 1,
          kind: 'gdrive',
          locator: 'gd-root-folder',
          priority: 30,
          syncEnabled: true,
        ),
      ],
      tracks: const [
        Track(
          id: 't-cloud-1',
          rootId: 'r-gd',
          path: 'A.flac',
          locator: 'gd-file-1',
          contentId: null,
          title: '云端歌曲',
          artist: '云端歌手',
          album: '云端专辑',
          albumArtist: '云端歌手',
          trackNo: 1,
          discNo: 1,
          year: 2024,
          genre: '',
          durationMs: 180000,
          bitrate: 0,
          sampleRate: 44100,
          channels: 2,
          format: 'flac',
          size: 5000000,
          mtime: 1000,
          coverId: null,
          sourceId: null,
          remoteId: null,
          addedAt: 1000,
          rev: 1,
          updatedAt: 1000,
          deletedAt: null,
        ),
      ],
      updatedAtMs: 1700000000000,
    );
    http.addFile(
      pcDir,
      'catalog.yxs',
      await sealMetaYxs(
        crypto,
        key: key,
        libraryId: libId,
        author: 'pc-1',
        fileName: 'catalog.yxs',
        kind: 'catalog',
        appVersion: '0.3.0',
        nowMs: 1700000000000,
        body: cat.body,
      ),
    );
    final seedClient = DriveWebCoreClient(
      drive: DriveWebApi(
        http: http,
        accessToken: ({bool forceRefresh = false}) async => 'tok',
      ),
      http: http,
      crypto: crypto,
      syncKey: key,
      libraryId: libId,
      deviceId: 'web-seed',
    );
    await seedClient.syncFromDrive();
    final cachedSnapshot = seedClient.exportLocalCache();
    await seedClient.dispose();

    // 构造未登录客户端（不传 syncKey 和 libraryId）：
    final guest = DriveWebCoreClient(
      drive: DriveWebApi(
        http: http,
        accessToken: ({bool forceRefresh = false}) async =>
            throw StateError('未登录不应请求 token'),
      ),
      http: http,
      crypto: crypto,
      deviceId: 'web-guest',
    );
    expect(guest.isCloudConnected, isFalse);
    expect(guest.loadLocalCache(cachedSnapshot, allowAnyLibrary: true), isTrue);
    expect(guest.store.cloudTrackCount, 1);

    // 免登录导入本地音频（含封面和同目录 .lrc）。
    final imported = guest.addLocalTracks(const [
      LocalBrowserTrackInput(
        relativePath: 'MyAlbum/01. 本地歌手 - 本地好歌.mp3',
        audioUrl: 'blob:audio-1',
        title: '本地好歌',
        artist: '本地歌手',
        album: 'MyAlbum',
        format: 'mp3',
        size: 123456,
        coverUrl: 'blob:cover-1',
        lrcText: '[00:01.00]本地同步歌词',
      ),
    ]);
    expect(imported.trackIds, hasLength(1));
    final localId = imported.trackIds.first;
    expect(guest.isLocalTrack(localId), isTrue);
    expect(guest.localAudioUrlOf(localId), 'blob:audio-1');
    expect(guest.fileIdOf(localId), isNull);
    expect(guest.store.trackCount, 2);

    // 封面与本地 .lrc 都能直接取到。
    final cover = await guest.call(CoreMethods.coverGet, {'trackId': localId});
    expect(cover['path'], 'blob:cover-1');
    final lrc = await guest.lyrics(localId);
    expect(lrc?.source, 'sidecar');
    expect(lrc?.lines.first.text, '本地同步歌词');

    // 本地曲目点红心、记历史不污染云端同步 outbox。
    await guest
        .call(CoreMethods.favoriteSet, {'trackId': localId, 'value': true});
    await guest.call(CoreMethods.historyRecord, {'trackId': localId});
    expect(guest.store.hasPendingPublish, isFalse);

    // 退出云端只清云端缓存，完整保留本地曲目。
    guest.detachCloudLibrary(clearCloudTracks: true);
    expect(guest.store.cloudTrackCount, 0);
    expect(guest.store.localTrackCount, 1);
    expect(guest.localAudioUrlOf(localId), 'blob:audio-1');

    // 清空本地曲目返回音频与封面 Blob URL 供释放。
    final revoked = guest.clearLocalTracks();
    expect(revoked, containsAll(['blob:audio-1', 'blob:cover-1']));
    expect(guest.store.trackCount, 0);

    await guest.dispose();
  });

  test('Web 端直扫 Google Drive 音乐目录：增量解析新歌标签、清理已删歌曲并发布 catalog.yxs', () async {
    final http = _FakeCloudHttp();
    final crypto = FakeCloudCrypto();
    final key = Uint8List.fromList(List.generate(32, (i) => i + 53));
    const libId = 'lib-web-scan';

    // 1. 建立 appDataFolder 同步目录，并由 pc-1 发布一份旧的 catalog.yxs（含 1 首保留歌 + 1 首即将被删的歌）。
    final appRoot = http.addFolder('appDataFolder', 'yinxia-sync');
    final v1 = http.addFolder(appRoot, 'v1');
    final libDir = http.addFolder(v1, 'lib-$libId');
    final devDir = http.addFolder(libDir, 'devices');
    final pcDir = http.addFolder(devDir, 'pc-1');

    // 2. 在普通 Google Drive 空间建好音乐目录：
    //    - OldKeep.flac：与 PC 清单一致（带非零毫秒，验证秒级对齐不触发 Range 重复下载）
    //    - NewAlbum/02. 新上传.flac：昨日新上传的 FLAC（带 STREAMINFO 90 秒 + VORBIS_COMMENT 标签）
    //    - Solo/夜曲 - 周杰伦.mp3：无标签文件，走文件名兜底
    //    - Notes.txt：非音频文件，忽略
    //    - OldRemoved.flac：已在 Drive 删除，应从曲库清理
    const driveRootFolderId = 'gd-music-root';
    http.addFolder('root', 'Music', space: 'drive', id: driveRootFolderId);
    final keepBytes = Uint8List(1024);
    final keepId = http.addFile(
      driveRootFolderId,
      'OldKeep.flac',
      keepBytes,
      space: 'drive',
      id: 'gd-keep-1',
      modifiedMs: 1700000000567,
    );
    final albumDirId =
        http.addFolder(driveRootFolderId, 'NewAlbum', space: 'drive');
    final newFlacBytes = _buildMiniFlacBytes(
      sampleRate: 44100,
      totalSamples: 44100 * 90,
      tags: const [
        'TITLE=新上传的歌',
        'ARTIST=新歌手',
        'ALBUM=新专辑',
        'TRACKNUMBER=2/10',
      ],
    );
    final newFlacId = http.addFile(
      albumDirId,
      '02. 新上传.flac',
      newFlacBytes,
      space: 'drive',
      id: 'gd-new-flac',
      modifiedMs: 1700000200345,
    );
    final soloDirId = http.addFolder(driveRootFolderId, 'Solo', space: 'drive');
    final newMp3Id = http.addFile(
      soloDirId,
      '周杰伦 - 夜曲.mp3',
      Uint8List.fromList([0xFF, 0xFB, 0x90, 0x00, 0x00, 0x00]),
      space: 'drive',
      id: 'gd-new-mp3',
      modifiedMs: 1700000300000,
    );
    http.addFile(
      driveRootFolderId,
      'Notes.txt',
      Uint8List.fromList(utf8.encode('ignore me')),
      space: 'drive',
    );

    final pcCat = encodeDriveCatalog(
      roots: const [
        LibraryRoot(
          id: 'root-gd-1',
          path: 'gdrive://folder/$driveRootFolderId',
          enabled: true,
          addedAt: 1000,
          trackCount: 2,
          kind: 'gdrive',
          displayName: 'Drive Music',
          locator: driveRootFolderId,
        ),
      ],
      tracks: [
        Track(
          id: 't-keep',
          rootId: 'root-gd-1',
          path: 'OldKeep.flac',
          locator: keepId,
          contentId: null,
          title: '保留老歌',
          artist: '老歌手',
          album: '老专辑',
          albumArtist: '老歌手',
          trackNo: 1,
          discNo: 1,
          year: 2023,
          genre: '',
          durationMs: 200000,
          bitrate: 0,
          sampleRate: 44100,
          channels: 2,
          format: 'flac',
          size: keepBytes.length,
          mtime: 1700000000000,
          coverId: null,
          sourceId: null,
          remoteId: null,
          addedAt: 1000,
          rev: 1,
          updatedAt: 1000,
          deletedAt: null,
        ),
        const Track(
          id: 't-removed',
          rootId: 'root-gd-1',
          path: 'OldRemoved.flac',
          locator: 'gd-removed-1',
          contentId: null,
          title: '已删旧歌',
          artist: '旧歌手',
          album: '旧专辑',
          albumArtist: '旧歌手',
          trackNo: 2,
          discNo: 1,
          year: 2022,
          genre: '',
          durationMs: 180000,
          bitrate: 0,
          sampleRate: 44100,
          channels: 2,
          format: 'flac',
          size: 4096,
          mtime: 1700000000000,
          coverId: null,
          sourceId: null,
          remoteId: null,
          addedAt: 1000,
          rev: 1,
          updatedAt: 1000,
          deletedAt: null,
        ),
      ],
      updatedAtMs: 1700000100000,
    );
    http.addFile(
      pcDir,
      'catalog.yxs',
      await sealMetaYxs(
        crypto,
        key: key,
        libraryId: libId,
        author: 'pc-1',
        fileName: 'catalog.yxs',
        kind: 'catalog',
        appVersion: '0.4.0',
        nowMs: 1700000100000,
        body: pcCat.body,
      ),
      modifiedMs: 1700000100000,
    );

    // 3. web-a 同步后直扫 Google Drive 文件夹。
    var nowMs = 1700000500000;
    final webA = DriveWebCoreClient(
      drive: DriveWebApi(
        http: http,
        accessToken: ({bool forceRefresh = false}) async => 'tok',
      ),
      http: http,
      crypto: crypto,
      syncKey: key,
      libraryId: libId,
      deviceId: 'web-a',
      now: () => DateTime.fromMillisecondsSinceEpoch(nowMs),
    );
    await webA.syncFromDrive();
    expect(webA.store.trackCount, 2);

    final result = await webA.scanDriveFolders();
    expect(result.rootsScanned, 1);
    expect(result.added, 2);
    expect(result.updated, 0);
    expect(result.removed, 1);
    expect(result.total, 3);

    // 未变动的 OldKeep.flac 不应发 Range 请求；仅新歌会拉前 256 KB 文件头。
    expect(http.rangeRequestedIds, isNot(contains(keepId)));
    expect(http.rangeRequestedIds, containsAll([newFlacId, newMp3Id]));

    // 校验新扫入歌曲的标签与时长。
    final flacTrack =
        webA.store.cloudTracks.firstWhere((t) => t.locator == newFlacId);
    expect(flacTrack.title, '新上传的歌');
    expect(flacTrack.artist, '新歌手');
    expect(flacTrack.album, '新专辑');
    expect(flacTrack.trackNo, 2);
    expect(flacTrack.durationMs, 90000);
    expect(flacTrack.mtime, 1700000200000);

    final mp3Track =
        webA.store.cloudTracks.firstWhere((t) => t.locator == newMp3Id);
    expect(mp3Track.artist, '周杰伦');
    expect(mp3Track.title, '夜曲');
    expect(mp3Track.album, 'Solo');

    // 已删旧歌已移除。
    expect(webA.store.cloudTracks.any((t) => t.id == 't-removed'), isFalse);

    // 4. 第二台网页端 web-b 同步：应直接拿到 3 首歌，且不会从 pc-1 的旧 catalog 复活已删歌曲。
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
      now: () => DateTime.fromMillisecondsSinceEpoch(nowMs + 1000),
    );
    await webB.syncFromDrive();
    expect(webB.store.trackCount, 3);
    expect(webB.store.cloudTracks.any((t) => t.locator == newFlacId), isTrue);
    expect(webB.store.cloudTracks.any((t) => t.locator == newMp3Id), isTrue);
    expect(webB.store.cloudTracks.any((t) => t.id == 't-removed'), isFalse);

    await webB.dispose();
    await webA.dispose();
  });

  test('多台设备（PC 与手机）各自发布同一 Drive 文件夹的 catalog.yxs 时自动按文件夹与 fileId 去重，曲目数不翻倍',
      () async {
    final http = _FakeCloudHttp();
    final crypto = FakeCloudCrypto();
    final key = Uint8List.fromList(List.generate(32, (i) => i + 77));
    const libId = 'lib-dedupe-catalog';

    final home = http.addFolder('appDataFolder', 'yinxia-sync');
    final v1 = http.addFolder(home, 'v1');
    final libDir = http.addFolder(v1, 'lib-$libId');
    final devDir = http.addFolder(libDir, 'devices');
    final pcDir = http.addFolder(devDir, 'pc-1');
    final androidDir = http.addFolder(devDir, 'android-1');

    // PC 与 Android 为同一个 Drive 文件夹（gd-folder-shared）各自生成了不同的 rootId 与 trackId。
    final pcCat = encodeDriveCatalog(
      roots: const [
        LibraryRoot(
          id: 'pc-root-uuid',
          path: 'gdrive://folder/gd-folder-shared',
          enabled: true,
          addedAt: 1000,
          trackCount: 2,
          kind: 'gdrive',
          displayName: '音乐',
          locator: 'gd-folder-shared',
        ),
      ],
      tracks: [
        _sampleTrack(
          id: 'pc-t1',
          rootId: 'pc-root-uuid',
          title: '人间',
          path: '王菲/人间.flac',
          locator: 'gd-file-1',
        ),
        _sampleTrack(
          id: 'pc-t2',
          rootId: 'pc-root-uuid',
          title: '暗涌',
          path: '王菲/暗涌.flac',
          locator: 'gd-file-2',
        ),
      ],
      updatedAtMs: 1700000100000,
    );
    final androidCat = encodeDriveCatalog(
      roots: const [
        LibraryRoot(
          id: 'android-root-uuid',
          path: 'gdrive://folder/gd-folder-shared',
          enabled: true,
          addedAt: 2000,
          trackCount: 2,
          kind: 'gdrive',
          displayName: '音乐',
          locator: 'gd-folder-shared',
        ),
      ],
      tracks: [
        _sampleTrack(
          id: 'android-t1',
          rootId: 'android-root-uuid',
          title: '人间',
          path: '王菲/人间.flac',
          locator: 'gd-file-1',
        ),
        _sampleTrack(
          id: 'android-t2',
          rootId: 'android-root-uuid',
          title: '暗涌',
          path: '王菲/暗涌.flac',
          locator: 'gd-file-2',
        ),
      ],
      updatedAtMs: 1700000200000,
    );

    http.addFile(
      pcDir,
      'catalog.yxs',
      await sealMetaYxs(
        crypto,
        key: key,
        libraryId: libId,
        author: 'pc-1',
        fileName: 'catalog.yxs',
        kind: 'catalog',
        appVersion: '0.7.3',
        nowMs: 1700000100000,
        body: pcCat.body,
      ),
    );
    http.addFile(
      androidDir,
      'catalog.yxs',
      await sealMetaYxs(
        crypto,
        key: key,
        libraryId: libId,
        author: 'android-1',
        fileName: 'catalog.yxs',
        kind: 'catalog',
        appVersion: '0.7.3',
        nowMs: 1700000200000,
        body: androidCat.body,
      ),
    );

    final web = DriveWebCoreClient(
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
    await web.syncFromDrive();
    expect(web.store.driveRoots, hasLength(1));
    expect(web.store.trackCount, 2, reason: '同一网盘目录的两份清单必须合并为 2 首，不能翻倍成 4 首');

    // 导出再从 localStorage 缓存恢复：依然保持 2 首不翻倍。
    final exported = web.exportLocalCache();
    final web2 = DriveWebCoreClient(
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
    expect(web2.loadLocalCache(exported), isTrue);
    expect(web2.store.driveRoots, hasLength(1));
    expect(web2.store.trackCount, 2);

    await web2.dispose();
    await web.dispose();
  });
}

/// 构造一段最小合法 FLAC 字节流（STREAMINFO + VORBIS_COMMENT），供标签/时长探针测试。
Uint8List _buildMiniFlacBytes({
  required int sampleRate,
  required int totalSamples,
  required List<String> tags,
}) {
  final out = BytesBuilder();
  out.add(ascii.encode('fLaC'));

  // Block 0: STREAMINFO (type=0, not last, length=34)
  final si = Uint8List(34);
  // 字节 10..17：20 位 sampleRate | 3 位 channels-1 | 5 位 bps-1 | 36 位 totalSamples
  const channelsMinus1 = 1; // 2 ch
  const bpsMinus1 = 15; // 16 bit
  si[10] = (sampleRate >> 12) & 0xFF;
  si[11] = (sampleRate >> 4) & 0xFF;
  si[12] = ((sampleRate & 0x0F) << 4) |
      ((channelsMinus1 & 0x07) << 1) |
      ((bpsMinus1 >> 4) & 0x01);
  si[13] = ((bpsMinus1 & 0x0F) << 4) | ((totalSamples >> 32) & 0x0F);
  si[14] = (totalSamples >> 24) & 0xFF;
  si[15] = (totalSamples >> 16) & 0xFF;
  si[16] = (totalSamples >> 8) & 0xFF;
  si[17] = totalSamples & 0xFF;
  out.add([0x00, 0x00, 0x00, 34]);
  out.add(si);

  // Block 1: VORBIS_COMMENT (type=4, last=true -> 0x84)
  final vc = BytesBuilder();
  void addU32Le(int v) => vc.add([
        v & 0xFF,
        (v >> 8) & 0xFF,
        (v >> 16) & 0xFF,
        (v >> 24) & 0xFF,
      ]);
  final vendor = utf8.encode('yinxia-test');
  addU32Le(vendor.length);
  vc.add(vendor);
  addU32Le(tags.length);
  for (final t in tags) {
    final bytes = utf8.encode(t);
    addU32Le(bytes.length);
    vc.add(bytes);
  }
  final vcBytes = vc.toBytes();
  out.add([
    0x84,
    (vcBytes.length >> 16) & 0xFF,
    (vcBytes.length >> 8) & 0xFF,
    vcBytes.length & 0xFF,
  ]);
  out.add(vcBytes);

  return out.toBytes();
}
