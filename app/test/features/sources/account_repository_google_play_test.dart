// design.md §19.6 Android 那一支：AccountRepository 拿 GoogleTokenSource 发的
// 令牌连 Drive、落账号和占位凭证、过期换令牌、401 带着旧令牌强刷、换账号
// 被拒、移除时撤销；最后一条是 iOS 的系统授权窗口（§20.4 落地注）。Drive 用回环
// 假服务，账号库是真的 libyinxia_core.dll（理由见 playlist_pages_test 头部注释）。
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:yinxia/core/ffi/core_methods.dart';
import 'package:yinxia/features/sources/account_repository.dart';
import 'package:yinxia/features/sources/credential_store.dart';
import 'package:yinxia/features/sources/gdrive_provider.dart';
import 'package:yinxia/features/sources/google_auth.dart';
import 'package:yinxia/features/sources/storage_provider.dart';

import '../../core_test_util.dart';

/// 假的 Google Play 服务：按顺序发 tokens，记下每次要的参数。[lifetime]
/// 是发出去的令牌还剩多久（零 = 发出来就过期）。
class _FakePlay implements GoogleTokenSource {
  _FakePlay({this.lifetime = const Duration(minutes: 50)});

  final tokens = <String>['t1', 't2', 't3'];
  final Duration lifetime;
  final requests = <({bool forceRefresh, String? staleToken})>[];
  final revoked = <String?>[];
  bool hasServices = true;
  int _issued = 0;

  @override
  Future<GoogleAccessToken> token(
      {required bool forceRefresh, String? staleToken}) async {
    requests.add((forceRefresh: forceRefresh, staleToken: staleToken));
    final token = tokens[_issued % tokens.length];
    _issued++;
    return (accessToken: token, expires: DateTime.now().add(lifetime));
  }

  @override
  Future<void> revoke(String? account) async {
    revoked.add(account);
  }

  @override
  Future<bool> available() async => hasServices;
}

/// 只认 about 的假 Drive：所有请求先看 Authorization 是不是 Bearer [accept]
/// （不是就 401），/drive/v3/about 回 [email]。
class _FakeDrive {
  _FakeDrive._(this.server);
  final HttpServer server;
  String email = 'Someone@Gmail.com';
  late String accept = 't1';

  static Future<_FakeDrive> start() async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final drive = _FakeDrive._(server);
    server.listen((request) async {
      final response = request.response;
      if (request.headers.value('authorization') != 'Bearer ${drive.accept}') {
        response.statusCode = 401;
        response.write(jsonEncode({
          'error': {'message': '401'}
        }));
      } else if (request.uri.path.endsWith('/about')) {
        response.write(jsonEncode({
          'user': {'emailAddress': drive.email, 'displayName': 'Someone'}
        }));
      } else {
        response.write(jsonEncode({'files': []}));
      }
      await response.close();
    });
    return drive;
  }

  Uri get endpoint => Uri.parse('http://127.0.0.1:${server.port}/drive/v3');
}

void main() {
  group('AccountRepository / Google Play 服务授权',
      skip: coreLibraryAvailable ? null : kNoCoreLibraryReason, () {
    late CoreFixture fixture;
    late _FakeDrive drive;

    setUp(() async {
      fixture = await CoreFixture.open();
      drive = await _FakeDrive.start();
    });

    tearDown(() async {
      await drive.server.close(force: true);
      // CoreFixture.open 挂的 addTearDown 负责 dispose 核心。
    });

    AccountRepository repo(_FakePlay play) =>
        AccountRepository(fixture.core, MemoryCredentialStore(),
            googlePlay: play, driveEndpoint: drive.endpoint);

    test('连接：问一次令牌，按 Drive 返回的邮箱落账号，凭证只是占位', () async {
      final play = _FakePlay();
      final store = MemoryCredentialStore();
      final accounts = AccountRepository(fixture.core, store,
          googlePlay: play, driveEndpoint: drive.endpoint);
      expect(accounts.onDeviceGoogle, isTrue);

      final id = await accounts.connectGoogleOnDevice();
      expect(play.requests, [(forceRefresh: false, staleToken: null)]);
      final linked = await accounts.list();
      expect(linked.single.kind, 'gdrive');
      expect(linked.single.id, id);
      expect(linked.single.identity, 'someone@gmail.com');
      expect(linked.single.displayName, 'Someone');
      expect(await store.read(id), (username: googlePlayUser, password: '{}'));
      // providerFor 给的就是连接时那一个缓存的 provider，不再找令牌。
      final provider = await accounts.providerFor(id) as GoogleDriveProvider;
      expect(identical(provider, await accounts.providerFor(id)), isTrue);
      await provider.ensureAuthorized();
      expect(play.requests, hasLength(1));
    });

    test('令牌过期后再要一个，把过期的旧令牌一起带回去', () async {
      final play = _FakePlay(lifetime: Duration.zero);
      final accounts = repo(play);
      final id = await accounts.connectGoogleOnDevice();
      final provider = await accounts.providerFor(id) as GoogleDriveProvider;
      await provider.ensureAuthorized();
      expect(play.requests, [
        (forceRefresh: false, staleToken: null),
        (forceRefresh: false, staleToken: 't1'),
      ]);
    });

    test('Drive 拒掉令牌时带着旧令牌强刷一次', () async {
      final play = _FakePlay();
      final accounts = repo(play);
      final id = await accounts.connectGoogleOnDevice();
      final provider = await accounts.providerFor(id) as GoogleDriveProvider;
      // 连接之后 Drive 改口只认 t2；手里的 t1 会先被 401。
      drive.accept = 't2';
      expect(await provider.account(),
          (email: 'someone@gmail.com', name: 'Someone'));
      expect(play.requests, [
        (forceRefresh: false, staleToken: null),
        (forceRefresh: true, staleToken: 't1'),
      ]);
    });

    test('重新授权时换了账号会被拒绝', () async {
      final play = _FakePlay();
      final accounts = repo(play);
      final id = await accounts.connectGoogleOnDevice();
      // 第二次发的令牌是 t2；Drive 改口回另一个账号的邮箱。
      drive.accept = 't2';
      drive.email = 'Other@Gmail.com';
      await expectLater(
          accounts.connectGoogleOnDevice(
              reconnect: (await accounts.list()).single),
          throwsA(isA<StorageException>()
              .having((e) => e.code, 'code', StorageErrorCode.authRequired)
              .having((e) => e.message, 'message', '请选择原来的 Google 账号')));
      expect((await accounts.list()).map((a) => a.id), [id]);
    });

    test('移除账号时撤销 Google Play 服务那边的授权', () async {
      final play = _FakePlay();
      final store = MemoryCredentialStore();
      final accounts = AccountRepository(fixture.core, store,
          googlePlay: play, driveEndpoint: drive.endpoint);
      final id = await accounts.connectGoogleOnDevice();
      await accounts.remove(id);
      expect(play.revoked, ['someone@gmail.com']);
      expect(await store.read(id), isNull);
      expect(await accounts.list(), isEmpty);
    });

    test('没有 Google Play 服务的机型不能连 Google Drive；桌面仓库恒能', () async {
      expect(
          await repo(_FakePlay()..hasServices = false).googleDriveAvailable(),
          isFalse);
      expect(await repo(_FakePlay()).googleDriveAvailable(), isTrue);
      expect(
          await AccountRepository(fixture.core, MemoryCredentialStore())
              .googleDriveAvailable(),
          isTrue);
    });

    test('桌面凭证：带 appdata 标记的能写，老的（只申请过只读）要重新授权', () async {
      final store = MemoryCredentialStore();
      final accounts =
          AccountRepository(fixture.core, store, driveEndpoint: drive.endpoint);
      // 一个账号一份凭证（providerFor 按账号缓存连接，所以两个账号分开建）。
      Future<StorageProvider> providerFor(String email, String password) async {
        final result = await fixture.core.call(CoreMethods.accountUpsert, {
          'kind': 'gdrive',
          'identity': email,
          'displayName': email,
        });
        final id = result['id'] as String;
        await store.write(id, (
          username: 'legacy.apps.googleusercontent.com',
          password: password
        ));
        return accounts.providerFor(id);
      }

      // 升级前连的账号：refresh token 只带 drive.readonly。
      final legacy = await providerFor(
              'legacy@gmail.com', jsonEncode({'secret': 's', 'refresh': 'r'}))
          as GoogleDriveProvider;
      expect(legacy.caps.canWrite, isFalse);
      expect(legacy.writeBlocked?.message, contains('重新授权'));
      // connectGoogle 现在把申请到的 scope 一起存进凭证。
      final fresh = await providerFor(
          'fresh@gmail.com',
          jsonEncode({
            'secret': 's',
            'refresh': 'r',
            'scopes': googleDriveScopes,
          })) as GoogleDriveProvider;
      expect(fresh.caps.canWrite, isTrue);
      expect(fresh.writeBlocked, isNull);
    });

    test('桌面仓库碰到手机上授权的占位凭证，要求重新授权', () async {
      final play = _FakePlay();
      final store = MemoryCredentialStore();
      final phone = AccountRepository(fixture.core, store,
          googlePlay: play, driveEndpoint: drive.endpoint);
      final id = await phone.connectGoogleOnDevice();
      final desktop =
          AccountRepository(fixture.core, store, driveEndpoint: drive.endpoint);
      final account = (await desktop.list()).single;
      await expectLater(
          desktop.providerFor(id),
          throwsA(isA<StorageException>()
              .having((e) => e.code, 'code', StorageErrorCode.authRequired)
              .having((e) => e.message, 'message', contains('另一台设备'))));
      await expectLater(
          desktop.reconnectGoogle(account, (_) async {}),
          throwsA(isA<StorageException>()
              .having((e) => e.code, 'code', StorageErrorCode.authRequired)));
    });

    // iOS：授权页由系统授权窗口弹，仓库自带给它的办法（authorizationPrompt），
    // connectGoogle 收到的 openBrowser 一次也不该被调到（design.md §20.4 落地注）。
    test('带授权窗口的仓库：不开浏览器，凭证和桌面一个样（带 refresh token）', () async {
      final tokens = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => tokens.close(force: true));
      tokens.listen((request) async {
        final form =
            Uri.splitQueryString(await utf8.decoder.bind(request).join());
        expect(form['grant_type'], 'authorization_code');
        expect(form['client_secret'], 's');
        expect(form['code'], 'from-window');
        request.response.write(jsonEncode({
          'access_token': 'access',
          'refresh_token': 'refresh',
          'expires_in': 3600
        }));
        await request.response.close();
      });
      final store = MemoryCredentialStore();
      final accounts = AccountRepository(fixture.core, store,
          authorizationPrompt: (request) async {
        // 授权窗口截下了 Google 跳回回环地址的那一下。
        request.intercepted(request.redirect.replace(queryParameters: {
          'state': request.authorization.queryParameters['state'],
          'code': 'from-window',
        }));
      },
          driveEndpoint: drive.endpoint,
          googleTokenEndpoint:
              Uri.parse('http://127.0.0.1:${tokens.port}/token'));
      expect(accounts.inAppGoogle, isTrue);
      expect(
          AccountRepository(fixture.core, MemoryCredentialStore()).inAppGoogle,
          isFalse);

      // 假 Drive 只认授权换回来的那个访问令牌。
      drive.accept = 'access';
      final id = await accounts.connectGoogle(
          (id: 'test.apps.googleusercontent.com', secret: 's'),
          (_) async => fail('iOS 上不该开浏览器'));
      final linked = await accounts.list();
      expect(linked.single.id, id);
      expect(linked.single.identity, 'someone@gmail.com');
      expect(
          jsonDecode((await store.read(id))!.password)['refresh'], 'refresh');
      // 之后要令牌和桌面一样走 refresh token，不再弹窗口（令牌还在有效期内，直接用）。
      final provider = await accounts.providerFor(id) as GoogleDriveProvider;
      expect(await provider.account(),
          (email: 'someone@gmail.com', name: 'Someone'));
    });
  });
}
