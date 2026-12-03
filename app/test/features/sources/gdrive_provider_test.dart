// design.md §19.17：以回环假服务验证 Drive 分页、授权和区间播放链路。
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:yinxia/core/ffi/core_client.dart';
import 'package:yinxia/core/ffi/core_methods.dart';
import 'package:yinxia/features/library/data/library_repository.dart';
import 'package:yinxia/features/sources/account_repository.dart';
import 'package:yinxia/features/sources/credential_store.dart';
import 'package:yinxia/features/sources/gdrive_provider.dart';
import 'package:yinxia/features/sources/google_auth.dart';
import 'package:yinxia/features/sources/remote_scanner.dart';
import 'package:yinxia/features/sources/storage_provider.dart';

import '../../core_test_util.dart';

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
    expect((accounts['accounts'] as List).single['config'], isEmpty);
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
}

class _DriveAccountRepository extends AccountRepository {
  _DriveAccountRepository(CoreClient core, this.drive)
      : super(core, MemoryCredentialStore());
  final GoogleDriveProvider drive;

  @override
  Future<StorageProvider> providerFor(String id) async => drive;
}
