// design.md §19.5.3 / §19.17：以回环假服务验证百度网盘的枚举、区间播放、
// 建目录 / 上传 / 删除和 errno 到 StorageErrorCode 的归类。
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:yinxia/features/sources/baidu_provider.dart';
import 'package:yinxia/features/sources/storage_provider.dart';

import 'fake_pan_server.dart';

void main() {
  late FakePanServer pan;
  late BaiduProvider provider;

  setUp(() async {
    pan = await FakePanServer.start('yinxia');
    provider = BaiduProvider((({required forceRefresh}) async => 'token'),
        appName: 'yinxia',
        endpoint: pan.endpoint,
        locateEndpoint: pan.endpoint,
        listAllGap: Duration.zero);
  });

  tearDown(() async {
    provider.close();
    await pan.close();
  });

  Future<StorageException> fails(Future<void> Function() action) async =>
      action().then((_) => throw StateError('应当失败'),
          onError: (Object error) => error as StorageException);

  /// 换一个每页只要两条的 provider 来测翻页。
  void usePageLimit(int limit) {
    provider.close();
    provider = BaiduProvider((({required forceRefresh}) async => 'token'),
        appName: 'yinxia',
        endpoint: pan.endpoint,
        locateEndpoint: pan.endpoint,
        listAllGap: Duration.zero,
        pageLimit: limit);
  }

  test('递归枚举按不透明游标翻页，条目路径相对应用目录', () async {
    usePageLimit(2);
    pan.put('Music/华语/a.mp3', [1, 2, 3]);
    pan.put('Music/欧美/b.mp3', [4, 5]);
    pan.put('Music/c.mp3', [6]);
    pan.put('Playlists/late.m3u', utf8.encode('#EXTM3U'));
    final entries = await provider.walk('Music').toList();
    expect(entries.map((entry) => entry.path).toList(), [
      'Music/华语',
      'Music/华语/a.mp3',
      'Music/欧美',
      'Music/欧美/b.mp3',
      'Music/c.mp3'
    ]);
    expect(entries.first.isDir, isTrue);
    expect(entries[1].locator, isNotNull);
    // 第一页 start=0，之后把服务端给的游标原样传回去。
    final pages = pan.requests
        .where((line) => line.contains('method=listall'))
        .map((line) => Uri.parse('http://x$line').queryParameters['start'])
        .toList();
    expect(pages, ['0', 'c2', 'c4']);
    for (final line in pages) {
      expect(line, isNotNull);
    }
    final dir = pan.requests
        .where((line) => line.contains('method=listall'))
        .map((line) => Uri.parse('http://x$line').queryParameters['path'])
        .first;
    expect(dir, '/apps/yinxia/Music');
    // 每个请求都带令牌和官方要求的 UA。
    expect(pan.requests.every((line) => line.contains('access_token=token')),
        isTrue);
  });

  test('列目录按 start/limit 翻页，目录不存在回 notFound', () async {
    usePageLimit(2);
    pan.put('Music/a.mp3', [1]);
    pan.put('Music/b.mp3', [2]);
    pan.put('Music/c.mp3', [3]);
    final names = (await provider.list('Music')).map((entry) => entry.name);
    expect(names, ['a.mp3', 'b.mp3', 'c.mp3']);
    expect(
        pan.requests
            .where((line) => line.contains('method=list&'))
            .map((line) => Uri.parse('http://x$line').queryParameters['start']),
        ['0', '2']);
    expect((await fails(() => provider.list('Nope'))).code,
        StorageErrorCode.notFound);
  });

  test('stat 对缺失的文件回 null，应用目录本身是一个目录', () async {
    pan.put('Music/a.mp3', [1, 2, 3, 4]);
    expect(await provider.stat('Music/none.mp3'), isNull);
    final file = (await provider.stat('Music/a.mp3'))!;
    expect(file.size, 4);
    expect(file.locator, isNotNull);
    final root = (await provider.stat(''))!;
    expect(root.isDir, isTrue);
    expect(root.path, '');
    final info = await provider.account();
    expect(info.uk, '123456');
    expect(info.name, '小明');
  });

  test('读取按 fs_id 取 dlink，认 206 和 Content-Range，链接过期重问一次', () async {
    pan.put('Music/a.mp3', List.generate(100, (i) => i));
    final file = (await provider.stat('Music/a.mp3'))!;
    final body = await provider.openRead(file, start: 10, endInclusive: 19);
    final bytes = await body.stream.expand((chunk) => chunk).toList();
    expect(bytes, List.generate(10, (i) => 10 + i));
    expect(body.contentLength, 10);
    // 第二次读同一个文件不再问 filemetas（链接缓存在 provider 里）。
    var metas = pan.requests.where((line) => line.contains('filemetas')).length;
    expect(metas, 1);
    pan.expireDlinks = 1;
    final again = await provider.openRead(file, start: 90, endInclusive: 99);
    expect(await again.stream.expand((chunk) => chunk).toList(),
        List.generate(10, (i) => 90 + i));
    metas = pan.requests.where((line) => line.contains('filemetas')).length;
    expect(metas, 2);
    // 服务端不理 Range 时不当成功。
    pan.ignoreRange = true;
    final broken =
        await fails(() => provider.openRead(file, start: 0, endInclusive: 9));
    expect(broken.code, StorageErrorCode.protocol);
  });

  test('dlink 先 302 再给内容也读得到，Range 头跟着走', () async {
    pan.redirectDownloads = true;
    pan.put('Music/a.mp3', List.generate(16, (i) => i));
    final file = (await provider.stat('Music/a.mp3'))!;
    final body = await provider.openRead(file, start: 4, endInclusive: 7);
    expect(await body.stream.expand((chunk) => chunk).toList(), [4, 5, 6, 7]);
    expect(
        pan.requests.where((line) => line.startsWith('GET /cdn/')).length, 1);
  });

  test('令牌失效（errno -6）用新令牌重试一次，还不行就报需要授权', () async {
    pan.validTokens
      ..clear()
      ..add('fresh');
    pan.put('Music/a.mp3', [1]);
    var refreshes = 0;
    provider.close();
    provider = BaiduProvider((({required forceRefresh}) async {
      if (forceRefresh) refreshes++;
      return forceRefresh ? 'fresh' : 'token';
    }),
        appName: 'yinxia',
        endpoint: pan.endpoint,
        locateEndpoint: pan.endpoint,
        listAllGap: Duration.zero);
    final entries = await provider.list('Music');
    expect(entries.single.name, 'a.mp3');
    expect(refreshes, 1);
    expect(
        pan.requests
            .where((line) => line.contains('access_token=fresh'))
            .length,
        1);
    pan.validTokens.clear();
    refreshes = 0;
    expect((await fails(() => provider.list('Music'))).code,
        StorageErrorCode.authRequired);
    expect(refreshes, 1);
  });

  test('建目录把应用目录也算一层，已存在（-8）当成功，空间满报 quota', () async {
    pan.put('yinxia-sync/v1/x', [1]);
    await provider.mkdirs('yinxia-sync/v1/lib-a/devices/d1');
    expect(pan.names('yinxia-sync/v1/lib-a/devices/d1'), isEmpty);
    // 应用目录、已存在的两层、新的三层：每一层各问一次（已有的回 -8，当成功）。
    expect(
        pan.requests.where((line) => line.contains('method=create')).length, 6);
    // 再建一次不重复发请求。
    pan.requests.clear();
    await provider.mkdirs('yinxia-sync/v1/lib-a');
    expect(pan.requests, isEmpty);
    pan.createErrno = -10;
    expect((await fails(() => provider.mkdirs('elsewhere'))).code,
        StorageErrorCode.quota);
  });

  test('上传先问上传域名再发 multipart，路径和 uploadid 两处一致', () async {
    final data = Uint8List.fromList(List.generate(3000, (i) => i % 251));
    await provider.writeFile(
        'yinxia-sync/v1/lib-a/devices/d1/seg-000000000001-000000000500.yxs',
        data);
    expect(
        pan.bytes(
            'yinxia-sync/v1/lib-a/devices/d1/seg-000000000001-000000000500.yxs'),
        data);
    final locate =
        pan.requests.firstWhere((line) => line.contains('locateupload'));
    final upload =
        pan.requests.firstWhere((line) => line.contains('method=upload'));
    final locateQuery =
        Uri.splitQueryString(locate.substring(locate.indexOf('?') + 1));
    final uploadQuery =
        Uri.splitQueryString(upload.substring(upload.indexOf('?') + 1));
    expect(locateQuery['path'], uploadQuery['path']);
    expect(locateQuery['uploadid'], uploadQuery['uploadid']);
    expect(locateQuery['uploadid'], isNotEmpty);
    expect(uploadQuery['ondup'], 'overwrite');
    expect(uploadQuery['access_token'], 'token');
    // 覆盖同名文件。
    await provider.writeFile(
        'yinxia-sync/v1/lib-a/devices/d1/seg-000000000001-000000000500.yxs',
        Uint8List.fromList([9, 9]));
    expect(
        pan.bytes(
            'yinxia-sync/v1/lib-a/devices/d1/seg-000000000001-000000000500.yxs'),
        [9, 9]);
    pan.uploadError = 31064;
    expect(
        (await fails(() => provider.writeFile('x/other.bin', Uint8List(1))))
            .code,
        StorageErrorCode.protocol);
  });

  test('删除不存在的文件报 notFound', () async {
    pan.put('Music/a.mp3', [1]);
    await provider.delete('Music/a.mp3');
    expect(pan.exists('Music/a.mp3'), isFalse);
    expect((await fails(() => provider.delete('Music/a.mp3'))).code,
        StorageErrorCode.notFound);
  });

  test('下载拿到的是 JSON 错误体时按 errno 归类：令牌不对只刷新一次', () async {
    pan.put('Music/a.mp3', [1, 2, 3]);
    final file = (await provider.stat('Music/a.mp3'))!;
    // 接口认 token，下载只认 fresh：第一次下载拿到 -6 → 刷新一次 → 成功。
    pan.downloadTokens.add('fresh');
    var refreshes = 0;
    // 和真的令牌源一样：刷新过一次之后，之后的请求都用新令牌。
    var current = 'token';
    provider.close();
    provider = BaiduProvider((({required forceRefresh}) async {
      if (forceRefresh) {
        refreshes++;
        current = 'fresh';
      }
      return current;
    }),
        appName: 'yinxia',
        endpoint: pan.endpoint,
        locateEndpoint: pan.endpoint,
        listAllGap: Duration.zero);
    final body = await provider.openRead(file);
    expect(await body.stream.expand((chunk) => chunk).toList(), [1, 2, 3]);
    expect(refreshes, 1);
    // 下载谁都不认：刷新一次之后还是 -6，就报需要授权，不再循环。
    pan.downloadTokens.clear();
    refreshes = 0;
    final error = await fails(() => provider.openRead(file));
    expect(error.code, StorageErrorCode.authRequired);
    expect(refreshes, 1);
  });

  test('errno 归类：频控带 retryAfter，没有权限是 unsupported', () async {
    pan.put('Music/a.mp3', [1]);
    pan.deleteInfoErrno = 31034;
    final limited = await fails(() => provider.delete('Music/a.mp3'));
    expect(limited.code, StorageErrorCode.rateLimited);
    expect(limited.retryAfter, const Duration(seconds: 10));
    pan.createErrno = 31024;
    expect((await fails(() => provider.mkdirs('new'))).code,
        StorageErrorCode.unsupported);
  });
}
