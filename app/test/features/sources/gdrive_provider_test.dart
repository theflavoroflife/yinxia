// design.md §19.17：以回环假服务验证 Drive 分页、授权和区间播放链路；iOS 的系统授权
// 窗口（回环端口收到回调、窗口截下来的回调地址，§20.4 落地注）也在下面。
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:yinxia/core/core_client.dart';
import 'package:yinxia/core/ffi/core_methods.dart';
import 'package:yinxia/features/library/data/library_repository.dart';
import 'package:yinxia/features/sources/account_repository.dart';
import 'package:yinxia/features/sources/credential_store.dart';
import 'package:yinxia/features/sources/gdrive_provider.dart';
import 'package:yinxia/features/sources/google_auth.dart';
import 'package:yinxia/features/sources/remote_scanner.dart';
import 'package:yinxia/features/sources/storage_provider.dart';

import '../../core_test_util.dart';
import 'fake_drive_server.dart';

void main() {
  test('Drive 文件夹链接只接受 Google Drive 的文件夹路径', () {
    expect(
        googleDriveFolderId(
            ' https://drive.google.com/drive/u/0/folders/test-id?usp=sharing '),
        'test-id');
    expect(
        () =>
            googleDriveFolderId('https://drive.google.com/file/d/test-id/view'),
        throwsFormatException);
    expect(
        () => googleDriveFolderId(
            'https://drive.google.com.example/drive/folders/test-id'),
        throwsFormatException);
  });
  test('浏览器回调成功后用原回调地址和 PKCE 校验值换取令牌', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    final http = HttpClient();
    addTearDown(() => http.close(force: true));
    final auth = GoogleDesktopAuth(
        (id: 'test.apps.googleusercontent.com', secret: 'fake&secret'),
        tokenEndpoint: Uri.parse('http://127.0.0.1:${server.port}/token'));
    Uri? authorization;
    server.listen((request) async {
      final body = await utf8.decoder.bind(request).join();
      final form = Uri.splitQueryString(body);
      final verifier = form['code_verifier']!;
      final challenge = base64Url
          .encode(sha256.convert(ascii.encode(verifier)).bytes)
          .replaceAll('=', '');
      final query = authorization!.queryParameters;
      final valid = request.method == 'POST' &&
          request.contentLength == utf8.encode(body).length &&
          form['grant_type'] == 'authorization_code' &&
          form['code'] == 'fake+code' &&
          form['client_secret'] == 'fake&secret' &&
          form['redirect_uri'] == query['redirect_uri'] &&
          challenge == query['code_challenge'];
      request.response.statusCode = valid ? 200 : 400;
      request.response.headers.set(HttpHeaders.contentEncodingHeader, 'gzip');
      request.response.add(gzip.encode(utf8.encode(jsonEncode(valid
          ? {
              'access_token': 'access',
              'refresh_token': 'refresh',
              'expires_in': 3600
            }
          : {'error': 'invalid_request'}))));
      await request.response.close();
    });
    final session = await auth.authorize((uri) async {
      authorization = uri;
      final query = uri.queryParameters;
      final redirect = Uri.parse(query['redirect_uri']!);
      final request = await http.getUrl(redirect.replace(
          queryParameters: {'state': query['state']!, 'code': 'fake+code'}));
      final response = await request.close();
      expect(await response.transform(utf8.decoder).join(),
          contains('Return to Yinxia'));
    });
    expect(session.accessToken, 'access');
    expect(session.refreshToken, 'refresh');
  });

  test('桌面授权用 PKCE 并拒绝 state 不匹配的回调', () async {
    final auth = GoogleDesktopAuth(
        (id: 'test.apps.googleusercontent.com', secret: 'test'));
    final http = HttpClient();
    addTearDown(() => http.close(force: true));
    await expectLater(auth.authorize((uri) async {
      final query = uri.queryParameters;
      expect(uri.host, 'accounts.google.com');
      expect(query['code_challenge_method'], 'S256');
      expect(query['code_challenge'], hasLength(43));
      expect(query['access_type'], 'offline');
      // 支持向用户指定/新建目录上传歌曲 + 应用数据目录写投递箱与省流副本。
      expect(query['scope'],
          'https://www.googleapis.com/auth/drive https://www.googleapis.com/auth/drive.appdata');
      final redirect = Uri.parse(query['redirect_uri']!);
      expect(redirect.host, '127.0.0.1');
      Future<int> deny(String state) async {
        final request = await http.getUrl(redirect.replace(
            queryParameters: {'state': state, 'error': 'access_denied'}));
        final response = await request.close();
        await response.drain<void>();
        return response.statusCode;
      }

      expect(await deny('wrong'), 400);
      expect(await deny(query['state']!), 200);
    }),
        throwsA(isA<StorageException>().having(
            (error) => error.code, 'code', StorageErrorCode.authRequired)));
  });

  // iOS：授权页由系统授权窗口弹出来（design.md §20.4 落地注）。回调多半是授权窗口里
  // 的网页访问回环地址、由回环端口收到的；万一窗口把这一跳截下来了，地址交给
  // intercepted。两种都换同一个令牌。换令牌和桌面完全一样。
  group('系统授权窗口', () {
    /// 假的 Google 令牌接口：记下收到的表单，回一对令牌（[status] 不是 200 时回一个失败）。
    Future<Uri> tokenServer(List<Map<String, String>> forms,
        {int status = 200}) async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      server.listen((request) async {
        forms
            .add(Uri.splitQueryString(await utf8.decoder.bind(request).join()));
        request.response.statusCode = status;
        request.response.write(jsonEncode({
          'access_token': 'access',
          'refresh_token': 'refresh',
          'expires_in': 3600
        }));
        await request.response.close();
      });
      return Uri.parse('http://127.0.0.1:${server.port}/token');
    }

    GoogleDesktopAuth auth(Uri tokenEndpoint) => GoogleDesktopAuth(
        (id: 'test.apps.googleusercontent.com', secret: 'test'),
        tokenEndpoint: tokenEndpoint);

    test('窗口截下的回调地址交给 intercepted 之后，用同一个回环地址换到令牌', () async {
      final forms = <Map<String, String>>[];
      Uri? seenRedirect;
      final session =
          await auth(await tokenServer(forms)).authorizeWith((request) async {
        expect(request.authorization.host, 'accounts.google.com');
        expect(request.redirect.host, '127.0.0.1');
        seenRedirect = request.redirect;
        request.intercepted(request.redirect.replace(queryParameters: {
          'state': request.authorization.queryParameters['state'],
          'code': 'fake+code',
        }));
      });
      expect(session.accessToken, 'access');
      expect(session.refreshToken, 'refresh');
      expect(forms.single['code'], 'fake+code');
      expect(forms.single['redirect_uri'], '$seenRedirect');
    });

    test('交给窗口的授权页带着回环回调地址和 login_hint；窗口取消就不换令牌', () async {
      final forms = <Map<String, String>>[];
      await expectLater(
          auth(await tokenServer(forms)).authorizeWith((request) async {
            final query = request.authorization.queryParameters;
            expect(request.authorization.host, 'accounts.google.com');
            expect(query['redirect_uri'], '${request.redirect}');
            expect(query['redirect_uri'], startsWith('http://127.0.0.1:'));
            expect(query['code_challenge_method'], 'S256');
            expect(query['login_hint'], 'a@gmail.com');
            throw const StorageException(
                StorageErrorCode.authRequired, '已取消 Google 授权');
          }, loginHint: 'a@gmail.com'),
          throwsA(isA<StorageException>()
              .having((e) => e.message, 'message', '已取消 Google 授权')));
      expect(forms, isEmpty);
    });

    test('state 不对的回调不收，等下一个对的', () async {
      final forms = <Map<String, String>>[];
      final session =
          await auth(await tokenServer(forms)).authorizeWith((request) async {
        request.intercepted(request.redirect
            .replace(queryParameters: {'state': 'wrong', 'code': 'x'}));
        request.intercepted(request.redirect.replace(queryParameters: {
          'state': request.authorization.queryParameters['state'],
          'code': 'real',
        }));
      });
      expect(session.accessToken, 'access');
      expect(forms.single['code'], 'real');
    });

    test('窗口没弹出来（prompt 抛错）：不换令牌，错误原样抛出', () async {
      final forms = <Map<String, String>>[];
      await expectLater(
          auth(await tokenServer(forms)).authorizeWith((request) async {
            throw const StorageException(
                StorageErrorCode.unsupported, '无法弹出 Google 授权窗口');
          }),
          throwsA(isA<StorageException>()
              .having((e) => e.code, 'code', StorageErrorCode.unsupported)
              .having((e) => e.message, 'message', '无法弹出 Google 授权窗口')));
      expect(forms, isEmpty);
    });

    test('回调到手之后窗口才报「取消」：不算失败', () async {
      final forms = <Map<String, String>>[];
      final session =
          await auth(await tokenServer(forms)).authorizeWith((request) async {
        request.intercepted(request.redirect.replace(queryParameters: {
          'state': request.authorization.queryParameters['state'],
          'code': 'late',
        }));
        throw const StorageException(
            StorageErrorCode.authRequired, '已取消 Google 授权');
      });
      expect(session.accessToken, 'access');
      expect(forms.single['code'], 'late');
    });

    // 系统没把那一跳当成回调、授权窗口真的访问了回环端口（design.md §20.6 #16）：
    // 回环端口收得到，收到之后叫 whenFinished 让窗口收场，不等窗口那边回话就去换令牌。
    test('窗口没截住跳转、真的访问了回环端口：照常换令牌，并叫 whenFinished 收场', () async {
      final forms = <Map<String, String>>[];
      var finished = 0;
      var ended = 0;
      final windowDone = Completer<void>();
      final http = HttpClient();
      addTearDown(() => http.close(force: true));
      final session =
          await auth(await tokenServer(forms)).authorizeWith((request) async {
        request.whenFinished(() => finished++);
        request.whenEnded(() => ended++);
        final page =
            await http.getUrl(request.redirect.replace(queryParameters: {
          'state': request.authorization.queryParameters['state'],
          'code': 'from-loopback',
        }));
        final response = await page.close();
        expect(await response.transform(utf8.decoder).join(),
            contains('Return to Yinxia'));
        // 窗口还开着（这个 future 还没完），换令牌不等它。
        await windowDone.future;
      }).timeout(const Duration(seconds: 5));
      expect(session.accessToken, 'access');
      expect(forms.single['code'], 'from-loopback');
      expect(finished, 1);
      expect(ended, 1, reason: '这一轮收场时也叫一声；窗口早就关了，再关是空操作');
      windowDone.complete();
    });

    // 超时也是同一条路（finally 里叫），只是三分钟等不起，这里用换令牌失败代替。
    test('没等到回调就收场（换令牌失败）：也叫一声 whenEnded，让窗口关掉', () async {
      final forms = <Map<String, String>>[];
      var finished = 0;
      var ended = 0;
      await expectLater(
          auth(await tokenServer(forms, status: 500))
              .authorizeWith((request) async {
            request.whenFinished(() => finished++);
            request.whenEnded(() => ended++);
            request.intercepted(request.redirect.replace(queryParameters: {
              'state': request.authorization.queryParameters['state'],
              'code': 'ok',
            }));
          }),
          throwsA(isA<StorageException>()
              .having((e) => e.message, 'message', 'Google 令牌请求失败（HTTP 500）')));
      expect(forms.single['code'], 'ok');
      expect(finished, 0, reason: '回调不是从回环端口来的');
      expect(ended, 1);
    });
  });

  test('Drive 分页保留同名文件并在 401 后刷新一次，再读取指定区间', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    var refreshes = 0;
    var acceptOldToken = true;
    server.listen((request) async {
      final response = request.response;
      if (request.uri.path.endsWith('/files')) {
        final pageTwo = request.uri.queryParameters.containsKey('pageToken');
        response.write(jsonEncode({
          if (!pageTwo) 'nextPageToken': 'second',
          'files': [
            {
              'id': pageTwo ? 'second' : 'first',
              'name': '同名.mp3',
              'mimeType': 'audio/mpeg',
              'size': '4',
            }
          ],
        }));
      } else if (request.headers.value('authorization') != 'Bearer fresh') {
        response.statusCode = 401;
      } else {
        if (request.headers.value('range') == 'bytes=1-2') {
          response.statusCode = 206;
          response.headers.set('Content-Range', 'bytes 1-2/4');
          response.add([22, 33]);
        } else {
          response.add([11, 22, 33, 44]);
        }
      }
      await response.close();
    });
    final provider = GoogleDriveProvider(({required forceRefresh}) async {
      if (forceRefresh) {
        refreshes++;
        acceptOldToken = false;
      }
      return acceptOldToken ? 'old' : 'fresh';
    }, endpoint: Uri.parse('http://127.0.0.1:${server.port}/drive/v3'));
    addTearDown(provider.close);
    final entries = await provider.list('folder', dirLocator: 'folder');
    expect(entries.map((file) => file.locator), ['first', 'second']);
    expect(entries.map((file) => file.path).toSet(), hasLength(2));
    expect(entries.map((file) => file.name), ['同名.mp3', '同名.mp3']);
    expect(await provider.readRange(entries.last, 1, 2), [22, 33]);
    expect(refreshes, 1);
  });

  // 应用数据目录里的读写（design.md §19.14 落地注）：投递箱同步全靠这几条。
  const appData = GoogleDriveProvider.appData;

  test('Drive 应用数据目录：按名字建目录、新建走 multipart、同名再写改成覆盖', () async {
    final drive = await FakeDriveServer.start();
    addTearDown(drive.close);
    final provider = GoogleDriveProvider(
        ({required forceRefresh}) async => 'token',
        endpoint: drive.endpoint,
        uploadEndpoint: drive.uploadEndpoint);
    addTearDown(provider.close);
    expect(provider.caps.canWrite, isTrue);

    await provider.mkdirs('$appData/yinxia-sync/v1/lib-a/devices/dev-1');
    expect(drive.names('$appData/yinxia-sync/v1/lib-a'), ['devices']);
    // 再 mkdirs 不重复建（目录 id 记住了，也不再逐层去问）。
    final asked = drive.requests.length;
    await provider.mkdirs('$appData/yinxia-sync/v1/lib-a/devices/dev-1');
    expect(drive.requests.skip(asked), isEmpty);

    final json = Uint8List.fromList(utf8.encode('{"format":"yinxia-sync"}'));
    await provider.writeFile('$appData/yinxia-sync/v1/library.json', json);
    expect(
        drive.requests.any((r) =>
            r.startsWith('POST /upload/drive/v3/files?uploadType=multipart')),
        isTrue);
    expect(drive.names('$appData/yinxia-sync/v1'), ['lib-a', 'library.json']);
    final listed = await provider.list('$appData/yinxia-sync/v1');
    expect(listed.map((e) => e.name), ['lib-a', 'library.json']);
    expect(listed.first.isDir, isTrue);
    final file = listed.last;
    expect(file.path, '$appData/yinxia-sync/v1/library.json');
    expect(file.isDir, isFalse);
    expect(utf8.decode(await provider.readRange(file, 0, file.size)),
        '{"format":"yinxia-sync"}');

    // 同名再写：不新建，覆盖原来那一份（PATCH upload … uploadType=media）。
    final before = drive.requests.length;
    await provider.writeFile('$appData/yinxia-sync/v1/library.json',
        Uint8List.fromList(utf8.encode('{}')));
    expect(
        drive.requests
            .skip(before)
            .any((r) => r.startsWith('PATCH /upload/drive/v3/files/')),
        isTrue);
    expect(drive.names('$appData/yinxia-sync/v1'), ['lib-a', 'library.json']);
    final again =
        (await provider.stat('$appData/yinxia-sync/v1/library.json'))!;
    expect(again.locator, file.locator);
    expect(again.size, 2);
    expect(utf8.decode(drive.bytes('$appData/yinxia-sync/v1/library.json')!),
        '{}');

    // stat：目录、没有的东西；列不存在的目录是 notFound（listMailboxDir 当空的）。
    expect(
        (await provider.stat('$appData/yinxia-sync/v1/lib-a'))!.isDir, isTrue);
    expect(await provider.stat('$appData/yinxia-sync/v1/nope'), isNull);
    await expectLater(
        provider.list('$appData/yinxia-sync/v1/missing'),
        throwsA(isA<StorageException>()
            .having((e) => e.code, 'code', StorageErrorCode.notFound)));

    // 删除；再删一次是 notFound。
    await provider.delete('$appData/yinxia-sync/v1/library.json');
    expect(drive.names('$appData/yinxia-sync/v1'), ['lib-a']);
    await expectLater(
        provider.delete('$appData/yinxia-sync/v1/library.json'),
        throwsA(isA<StorageException>()
            .having((e) => e.code, 'code', StorageErrorCode.notFound)));
  });

  test('Drive 列目录时同名多份只留最新的；写入报 403 配额 → quota', () async {
    final drive = await FakeDriveServer.start();
    addTearDown(drive.close);
    final provider = GoogleDriveProvider(
        ({required forceRefresh}) async => 'token',
        endpoint: drive.endpoint,
        uploadEndpoint: drive.uploadEndpoint);
    addTearDown(provider.close);

    // 两台设备同时建出来的两份 library.json：旧的那份列的时候就被删掉。
    drive.put('$appData/yinxia-sync/library.json', 'newer');
    drive.put('$appData/yinxia-sync/library.json', 'older', older: true);
    final listed = await provider.list('$appData/yinxia-sync');
    expect(listed.map((e) => e.name), ['library.json']);
    expect(utf8.decode(drive.bytes('$appData/yinxia-sync/library.json')!),
        'newer');
    expect(drive.names('$appData/yinxia-sync'), ['library.json']);

    // 空间不够：Google 回 403 + storageQuotaExceeded。
    drive.failWritesFrom = drive.writes + 1;
    await expectLater(
        provider.writeFile('$appData/yinxia-sync/seg.yxs', Uint8List(4)),
        throwsA(isA<StorageException>()
            .having((e) => e.code, 'code', StorageErrorCode.quota)));
  });

  test('Drive 音乐文件夹那一侧仍然只读；老凭证没有 appdata 时提示重新授权', () async {
    final drive = await FakeDriveServer.start();
    addTearDown(drive.close);
    final provider = GoogleDriveProvider(
        ({required forceRefresh}) async => 'token',
        endpoint: drive.endpoint,
        uploadEndpoint: drive.uploadEndpoint);
    addTearDown(provider.close);
    for (final action in [
      () => provider.writeFile('folder-id/a.yxs', Uint8List(1)),
      () => provider.mkdirs('folder-id/sub'),
      () => provider.delete('folder-id/a.yxs'),
    ]) {
      await expectLater(
          action(),
          throwsA(isA<StorageException>()
              .having((e) => e.code, 'code', StorageErrorCode.unsupported)));
    }
    expect(drive.requests, isEmpty, reason: '只读的路径不发请求');

    // 桌面上早先的授权只有 drive.readonly：能读、不能写，原因说清楚。
    final old = GoogleDriveProvider(({required forceRefresh}) async => 'token',
        endpoint: drive.endpoint,
        uploadEndpoint: drive.uploadEndpoint,
        canWrite: false);
    addTearDown(old.close);
    expect(old.caps.canWrite, isFalse);
    expect(old.writeBlocked?.message, contains('重新授权'));
    expect(await old.stat('$appData/nothing/here'), isNull);
    await expectLater(
        old.writeFile('$appData/yinxia-sync/library.json', Uint8List(1)),
        throwsA(isA<StorageException>()
            .having((e) => e.code, 'code', StorageErrorCode.authRequired)
            .having((e) => e.message, 'message', contains('重新授权'))));
  });

  test('Drive 递归扫描中文子目录中的 MP3 并保留文件 ID', () async {
    final fixture = await CoreFixture.open();
    final mp3Probe = List<int>.filled(4096, 0);
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    server.listen((request) async {
      final response = request.response;
      if (request.uri.path.endsWith('/shortcut-id')) {
        response.write(jsonEncode({
          'id': 'shortcut-id',
          'name': '音乐链接',
          'mimeType': 'application/vnd.google-apps.shortcut',
          'shortcutDetails': {
            'targetId': 'folder-id',
            'targetMimeType': 'application/vnd.google-apps.folder',
          },
        }));
      } else if (request.uri.path.endsWith('/folder-id') &&
          request.uri.queryParameters['supportsAllDrives'] == 'true') {
        response.write(jsonEncode({
          'id': 'folder-id',
          'name': 'musice',
          'mimeType': 'application/vnd.google-apps.folder',
        }));
      } else if (request.uri.path.endsWith('/files')) {
        final query = request.uri.queryParameters['q'];
        response.write(jsonEncode({
          'files': switch (query) {
            "'folder-id' in parents and trashed=false" => [
                {
                  'id': 'artist-id',
                  'name': '王菲',
                  'mimeType': 'application/vnd.google-apps.folder',
                }
              ],
            "'artist-id' in parents and trashed=false" => [
                {
                  'id': 'song-id',
                  'name': '歌.mp3',
                  'mimeType': 'audio/mpeg',
                  'size': '${mp3Probe.length}',
                  'modifiedTime': '2026-01-01T00:00:00Z',
                }
              ],
            _ => [],
          },
        }));
      } else if (request.uri.path.endsWith('/song-id') &&
          request.headers.value('range') == 'bytes=0-${mp3Probe.length - 1}') {
        response.statusCode = 206;
        response.headers.set('Content-Range',
            'bytes 0-${mp3Probe.length - 1}/${mp3Probe.length}');
        response.add(mp3Probe);
      } else {
        response.statusCode = 404;
      }
      await response.close();
    });
    final provider = GoogleDriveProvider(
        ({required forceRefresh}) async => 'token',
        endpoint: Uri.parse('http://127.0.0.1:${server.port}/drive/v3'));
    addTearDown(provider.close);
    await fixture.core.call(CoreMethods.accountUpsert, {
      'kind': 'gdrive',
      'identity': 'test@example.com',
      'displayName': 'Drive',
      'config': {'accessToken': 'should-not-persist'},
    });
    final accounts = await fixture.core.call(CoreMethods.accountList);
    // config 只留认得的键：accessToken 不落库；useProxy 是 Google Drive 的缺省值
    //（FR-7.7，§19.5.5）。
    expect((accounts['accounts'] as List).single['config'], {'useProxy': true});
    final repo = _DriveAccountRepository(fixture.core, provider);
    final locator = googleDriveFolderId(
        'https://drive.google.com/drive/folders/shortcut-id');
    final rootId =
        await repo.addFolder((await repo.list()).single, '', locator: locator);
    final library = LibraryRepository(fixture.core);
    final folder = (await library.roots()).single;
    expect(folder.id, rootId);
    expect(folder.locator, 'folder-id');
    expect(folder.priority, 30);
    final scan = await RemoteScanner(fixture.core, fixture.dir.path)
        .scan(folder, provider);
    expect(scan['added'], 1);
    expect(scan['folders'], 1);
    expect(scan['files'], 1);
    expect(scan['audioFiles'], 1);
    final track = (await library.queryTracks()).items.single;
    expect(track.locator, 'song-id');
    expect(track.path, '王菲/歌.mp3');
  }, skip: coreLibraryAvailable ? null : kNoCoreLibraryReason);

  test(
      'Drive listOtherRootFolders 发现 Computers 顶层目录、过滤 My Drive 与嵌套子目录，searchFolders 按名全局检索',
      () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    final queries = <String>[];
    server.listen((request) async {
      final response = request.response;
      response.headers.contentType = ContentType.json;
      final q = request.uri.queryParameters['q'] ?? '';
      if (q.isNotEmpty) queries.add(q);
      if (request.uri.path.endsWith('/files/root')) {
        response.write(jsonEncode({'id': 'my-drive-root-id'}));
      } else if (request.uri.path.endsWith('/files') &&
          q.contains("name contains")) {
        response.write(jsonEncode({
          'files': [
            {
              'id': 'pc-music-id',
              'name': "Bob's Music",
              'mimeType': 'application/vnd.google-apps.folder',
              'modifiedTime': '2026-12-17T00:00:00Z',
            },
          ],
        }));
      } else if (request.uri.path.endsWith('/files') &&
          q.contains("'root' in parents")) {
        // My Drive 根含一个普通目录和一个文件夹快捷方式。
        response.write(jsonEncode({
          'files': [
            {
              'id': 'mydrive-sub',
              'name': 'Docs',
              'mimeType': 'application/vnd.google-apps.folder',
              'modifiedTime': '2026-12-17T00:00:00Z',
            },
            {
              'id': 'shortcut-entry',
              'name': 'Music Shortcut',
              'mimeType': 'application/vnd.google-apps.shortcut',
              'modifiedTime': '2026-12-17T00:00:00Z',
              'shortcutDetails': {
                'targetId': 'pc-music-id',
                'targetMimeType': 'application/vnd.google-apps.folder',
              },
            },
          ],
        }));
      } else if (request.uri.path.endsWith('/files')) {
        // 全部文件夹：含 My Drive 根子目录、Computers 顶层目录及其嵌套子目录。
        response.write(jsonEncode({
          'files': [
            {
              'id': 'mydrive-sub',
              'name': 'Docs',
              'mimeType': 'application/vnd.google-apps.folder',
              'parents': ['my-drive-root-id'],
              'modifiedTime': '2026-12-17T00:00:00Z',
            },
            {
              'id': 'pc-container',
              'name': '我的电脑',
              'mimeType': 'application/vnd.google-apps.folder',
              'parents': ['hidden-computers-root'],
              'modifiedTime': '2026-12-17T00:00:00Z',
            },
            {
              'id': 'pc-music-id',
              'name': 'Music',
              'mimeType': 'application/vnd.google-apps.folder',
              'parents': ['pc-container'],
              'modifiedTime': '2026-12-17T00:00:00Z',
            },
            {
              'id': 'shared-top',
              'name': '共享歌单库',
              'mimeType': 'application/vnd.google-apps.folder',
              'modifiedTime': '2026-12-17T00:00:00Z',
            },
          ],
        }));
      } else {
        response.statusCode = 404;
      }
      await response.close();
    });

    final provider = GoogleDriveProvider(
      ({required forceRefresh}) async => 'token',
      endpoint: Uri.http(InternetAddress.loopbackIPv4.address, '/drive/v3')
          .replace(port: server.port),
    );
    addTearDown(provider.close);

    // 1. list('') 也能解析文件夹快捷方式。
    final rootItems = await provider.list('');
    expect(rootItems.map((e) => (e.name, e.locator, e.isDir)), [
      ('Docs', 'mydrive-sub', true),
      ('Music Shortcut', 'pc-music-id', true),
    ]);

    // 2. listOtherRootFolders 只返回 Computers 顶层与共享顶层，不重复列 My Drive 也不泄漏嵌套子目录。
    final others = await provider.listOtherRootFolders();
    expect(others.map((e) => (e.name, e.locator)).toSet(), {
      ('我的电脑', 'pc-container'),
      ('共享歌单库', 'shared-top'),
    });

    // 3. searchFolders 转义单引号并按名检索。
    final found = await provider.searchFolders("Bob's");
    expect(found.single.locator, 'pc-music-id');
    expect(queries.last, contains(r"name contains 'Bob\'s'"));
  });

  test('Drive createUserFolder、findChildFile 与流式 uploadFileToFolder', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    final uploadedBytes = <int>[];
    String? createdFolderName;
    String? uploadInitName;

    server.listen((request) async {
      final response = request.response;
      if (request.method == 'GET' && request.uri.path.endsWith('/files')) {
        final q = request.uri.queryParameters['q'] ?? '';
        response.headers.contentType = ContentType.json;
        if (q.contains("name='已有歌.flac'")) {
          response.write(jsonEncode({
            'files': [
              {
                'id': 'exist-file-1',
                'name': '已有歌.flac',
                'mimeType': 'audio/flac',
                'size': '1234',
                'modifiedTime': '2026-12-21T00:00:00Z',
              },
            ],
          }));
        } else {
          response.write(jsonEncode({'files': []}));
        }
      } else if (request.method == 'POST' &&
          request.uri.path == '/drive/v3/files') {
        final body = jsonDecode(await utf8.decoder.bind(request).join())
            as Map<String, dynamic>;
        createdFolderName = body['name'] as String?;
        response.statusCode = 201;
        response.headers.contentType = ContentType.json;
        response.write(jsonEncode({
          'id': 'new-folder-id',
          'name': createdFolderName,
          'mimeType': 'application/vnd.google-apps.folder',
          'modifiedTime': '2026-12-21T00:00:00Z',
        }));
      } else if (request.method == 'POST' &&
          request.uri.path == '/upload/drive/v3/files' &&
          request.uri.queryParameters['uploadType'] == 'resumable') {
        final body = jsonDecode(await utf8.decoder.bind(request).join())
            as Map<String, dynamic>;
        uploadInitName = body['name'] as String?;
        response.statusCode = 200;
        response.headers.set(
          HttpHeaders.locationHeader,
          'http://${InternetAddress.loopbackIPv4.address}:${server.port}/upload-session/1',
        );
      } else if (request.method == 'PUT' &&
          request.uri.path == '/upload-session/1') {
        await for (final chunk in request) {
          uploadedBytes.addAll(chunk);
        }
        response.statusCode = 200;
        response.headers.contentType = ContentType.json;
        response.write(jsonEncode({
          'id': 'uploaded-song-1',
          'name': uploadInitName,
          'mimeType': 'audio/flac',
          'size': '${uploadedBytes.length}',
          'modifiedTime': '2026-12-21T00:00:00Z',
        }));
      } else {
        response.statusCode = 404;
      }
      await response.close();
    });

    final base = Uri.http(InternetAddress.loopbackIPv4.address, '')
        .replace(port: server.port);
    final provider = GoogleDriveProvider(
      ({required forceRefresh}) async => 'token',
      endpoint: base.replace(path: '/drive/v3'),
      uploadEndpoint: base.replace(path: '/upload/drive/v3'),
    );
    addTearDown(provider.close);

    // 1. 无写权限的老账号：拦截 createUserFolder 并给出重新授权提示。
    final readonly = GoogleDriveProvider(
      ({required forceRefresh}) async => 'token',
      endpoint: base.replace(path: '/drive/v3'),
      uploadEndpoint: base.replace(path: '/upload/drive/v3'),
      canWrite: true,
      canWriteDrive: false,
    );
    addTearDown(readonly.close);
    await expectLater(
      readonly.createUserFolder('root', '2026新歌'),
      throwsA(isA<StorageException>()
          .having((e) => e.code, 'code', StorageErrorCode.authRequired)),
    );

    // 2. 新建文件夹 + 查找同名文件。
    final created = await provider.createUserFolder('music-root', '2026新歌');
    expect(created.existed, isFalse);
    expect(created.entry.locator, 'new-folder-id');
    expect(createdFolderName, '2026新歌');

    final hit = await provider.findChildFile('music-root', '已有歌.flac');
    expect(hit?.locator, 'exist-file-1');
    expect(hit?.size, 1234);

    // 3. 流式分块上传本地文件并回报进度。
    final tempDir = await Directory.systemTemp.createTemp('yx-gdrive-up-');
    addTearDown(() => tempDir.delete(recursive: true));
    final sampleFile = File('${tempDir.path}/周杰伦 - 晴天.flac');
    final sampleData = List<int>.generate(256 * 1024, (i) => i & 0xFF);
    await sampleFile.writeAsBytes(sampleData);

    var lastSent = 0;
    final uploaded = await provider.uploadFileToFolder(
      parentId: 'new-folder-id',
      name: '周杰伦 - 晴天.flac',
      file: sampleFile,
      mimeType: 'audio/flac',
      onProgress: (sent, total) => lastSent = sent,
    );
    expect(uploaded.locator, 'uploaded-song-1');
    expect(uploadedBytes, sampleData);
    expect(lastSent, sampleData.length);
  });
}

class _DriveAccountRepository extends AccountRepository {
  _DriveAccountRepository(CoreClient core, this.drive)
      : super(core, MemoryCredentialStore());
  final GoogleDriveProvider drive;

  @override
  Future<StorageProvider> providerFor(String id) async => drive;
}
