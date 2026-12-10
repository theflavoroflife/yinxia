// design.md §19.2 #23（FR-7.7）：AccountRepository 按「网络代理」设置和账号的
// 「走代理」开关建连接。要连的地址指向 0.0.0.0:9——它不是回环地址（回环一律
// 直连，走不到代理），直连又连不出去；回环上起一个假代理记下收到的请求。
// 请求真的到了代理手里，才算「走了代理」。账号库是真的 libyinxia_core.dll
//（理由见 playlist_pages_test 头部注释）。
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:yinxia/core/ffi/core_methods.dart';
import 'package:yinxia/core/models/account.dart';
import 'package:yinxia/core/net/proxy.dart';
import 'package:yinxia/features/sources/account_repository.dart';
import 'package:yinxia/features/sources/credential_store.dart';
import 'package:yinxia/features/sources/gdrive_provider.dart';
import 'package:yinxia/features/sources/google_auth.dart';
import 'package:yinxia/features/sources/storage_provider.dart';
import 'package:yinxia/features/sources/webdav_provider.dart';

import '../../core_test_util.dart';

/// 「只有经过代理才到得了」的地址：0.0.0.0 不是回环地址，而直连它在 Windows 上
/// 立刻连不出去。端口 9 上什么都没有。
const _unreachable = '0.0.0.0:9';
Uri _driveAt(String authority) => Uri.parse('http://$authority/drive/v3');

/// 一直发同一个令牌的假 Google Play 服务（Android 那一支：令牌不经过网络）。
class _FakePlay implements GoogleTokenSource {
  @override
  Future<GoogleAccessToken> token(
          {required bool forceRefresh, String? staleToken}) async =>
      (
        accessToken: 't1',
        expires: DateTime.now().add(const Duration(hours: 1)),
      );

  @override
  Future<void> revoke(String? account) async {}

  @override
  Future<bool> available() async => true;
}

/// 回环上的一个假服务，兼两个角色：代理（收到的请求目标是 [_unreachable]）和
/// 直连的假 Drive / WebDAV（请求目标是它自己）。每条请求连方法、目标和 Host
/// 头一起记下——经过代理的请求，Host 头是原本要连的那个地址。
class _FakeServer {
  _FakeServer._(this.server);
  final HttpServer server;

  final requests = <({
    String method,
    String target,
    String host,
    String? proxyAuthorization,
  })>[];

  /// 经过代理收到的请求。
  Iterable<
      ({
        String method,
        String target,
        String host,
        String? proxyAuthorization
      })> get viaProxy => requests.where((r) => r.host == _unreachable);

  static Future<_FakeServer> start() async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final fake = _FakeServer._(server);
    server.listen((request) async {
      await request.drain<void>();
      fake.requests.add((
        method: request.method,
        target: request.uri.toString(),
        host: request.headers.value(HttpHeaders.hostHeader) ?? '',
        proxyAuthorization: request.headers.value('proxy-authorization'),
      ));
      final reply = request.response;
      if (request.method == 'PROPFIND') {
        reply.statusCode = 207;
        reply.headers.contentType =
            ContentType('application', 'xml', charset: 'utf-8');
        reply.write('<D:multistatus xmlns:D="DAV:"><D:response><D:href>/dav/'
            '</D:href><D:propstat><D:prop><D:resourcetype><D:collection/>'
            '</D:resourcetype></D:prop><D:status>HTTP/1.1 200 OK</D:status>'
            '</D:propstat></D:response></D:multistatus>');
      } else if (request.uri.path == '/token') {
        // 换令牌的接口。
        reply.write(jsonEncode({
          'access_token': 'access',
          'refresh_token': 'refresh',
          'expires_in': 3600,
        }));
      } else {
        // Drive 的「我是谁」。
        reply.write(jsonEncode({
          'user': {'emailAddress': 'viaproxy@gmail.com', 'displayName': '经代理'}
        }));
      }
      await reply.close();
    });
    return fake;
  }

  /// 把这个假服务当代理用的设置。
  ProxySettings manualProxy() =>
      ProxySettings(mode: ProxyMode.manual, url: '127.0.0.1:${server.port}');

  /// 这个假服务自己的 Drive 地址（直连才到得了：回环地址一律直连）。
  Uri get driveEndpoint => _driveAt('127.0.0.1:${server.port}');
}

const _account = (email: 'viaproxy@gmail.com', name: '经代理');

void main() {
  test('升级前存的账号没有「走代理」这个键：Google Drive 按走算，其余按不走算', () {
    StorageAccount account(String kind, Map<String, dynamic> config) =>
        StorageAccount.fromJson({
          'id': '1',
          'kind': kind,
          'identity': 'x',
          'displayName': 'x',
          'config': config,
          'useForSync': true,
        });
    for (final kind in ['webdav', 'baidu']) {
      expect(account(kind, {}).useProxy, isFalse, reason: kind);
      expect(account(kind, {'useProxy': true}).useProxy, isTrue, reason: kind);
    }
    expect(account('gdrive', {}).useProxy, isTrue);
    expect(account('gdrive', {'useProxy': false}).useProxy, isFalse);
    // 坏值（不是 bool）按缺省算。
    expect(account('gdrive', {'useProxy': 'yes'}).useProxy, isTrue);
    expect(account('webdav', {'useProxy': 1}).useProxy, isFalse);
  });

  group('AccountRepository / 网络代理（FR-7.7）',
      skip: coreLibraryAvailable ? null : kNoCoreLibraryReason, () {
    late CoreFixture fixture;
    late _FakeServer server;
    late List<AccountRepository> repos;

    setUp(() async {
      fixture = await CoreFixture.open();
      server = await _FakeServer.start();
      repos = [];
    });

    tearDown(() async {
      for (final repo in repos) {
        repo.close();
      }
      await server.server.close(force: true);
      // CoreFixture.open 挂的 addTearDown 负责 dispose 核心。
    });

    /// 全局设置由 [settings] 现读；系统代理当没开（不读这台机器的注册表）。
    AccountRepository repo(ProxySettings Function() settings,
        {Uri? driveEndpoint, MemoryCredentialStore? store}) {
      final accounts = AccountRepository(
          fixture.core, store ?? MemoryCredentialStore(),
          googlePlay: _FakePlay(),
          driveEndpoint: driveEndpoint ?? _driveAt(_unreachable),
          proxyRules: ProxyRules(
              settings: settings, system: () => SystemProxy.disabled));
      repos.add(accounts);
      return accounts;
    }

    test('新连的 Google 账号缺省走代理：访问 Drive 的请求真的到了代理手里', () async {
      final accounts = repo(server.manualProxy);
      final id = await accounts.connectGoogleOnDevice();
      expect(server.viaProxy.map((r) => r.target),
          [contains('${_driveAt(_unreachable)}/about')]);
      expect((await accounts.list()).single.config, {'useProxy': true});
      // 之后用的连接池同样走代理。
      final provider = await accounts.providerFor(id) as GoogleDriveProvider;
      expect(await provider.account(), _account);
      expect(server.viaProxy, hasLength(2));
      // 设置页上的状态行和「连不上」的提示都说得出经过的是哪个代理。
      expect(accounts.proxyStatus(),
          'Google Drive 的连接将经过代理 127.0.0.1:${server.server.port}。');
      expect(accounts.googleOfflineHint(useProxy: true),
          contains('已经经过代理 127.0.0.1:${server.server.port} 连接，仍然连不上'));
      expect(accounts.googleOfflineHint(useProxy: false),
          contains('这个账号没有开「走代理」，所以是直连'));
    });

    test('关掉「走代理」：请求不再经过代理，缓存的连接池换掉；再打开又经过', () async {
      final accounts = repo(server.manualProxy);
      final id = await accounts.connectGoogleOnDevice();
      final first = await accounts.providerFor(id);
      await accounts.setUseProxy((await accounts.list()).single, false);
      expect((await accounts.list()).single.config, {'useProxy': false});
      final provider = await accounts.providerFor(id) as GoogleDriveProvider;
      expect(identical(provider, first), isFalse, reason: '换了一个按新设置建的连接池');
      // 直连到不了这个地址（报 offline）。别的平台即使连得出去也不该经过
      // 代理——要紧的是代理那边没有新请求。
      try {
        await provider.account().timeout(const Duration(seconds: 30));
      } on Object {
        // 连不上是正常的。
      }
      expect(server.viaProxy, hasLength(1));

      await accounts.setUseProxy((await accounts.list()).single, true);
      final restored = await accounts.providerFor(id) as GoogleDriveProvider;
      expect(identical(restored, provider), isFalse);
      expect(await restored.account(), _account);
      expect(server.viaProxy, hasLength(2));
      expect((await accounts.list()).single.config, {'useProxy': true});
    });

    test('全局设成「不使用代理」：新连的 Google 账号也直连，连不上就不落账号', () async {
      final accounts = repo(() => const ProxySettings(mode: ProxyMode.none));
      await expectLater(
          accounts.connectGoogleOnDevice().timeout(const Duration(seconds: 30)),
          throwsA(isA<StorageException>()));
      expect(server.requests, isEmpty, reason: '设成了不使用代理，请求不该经过代理');
      expect(await accounts.list(), isEmpty);
    });

    test('重新授权时沿用账号自己的「走代理」开关：关着的不会被改回开', () async {
      final store = MemoryCredentialStore();
      final id = (await fixture.core.call(CoreMethods.accountUpsert, {
        'kind': 'gdrive',
        'identity': 'viaproxy@gmail.com',
        'displayName': 'X',
        'config': {'useProxy': false},
      }))['id'] as String;
      await store.write(id, (username: googlePlayUser, password: '{}'));
      // Drive 地址换成直连才到得了的，好让「重新授权」走得通。
      final accounts = repo(server.manualProxy,
          driveEndpoint: server.driveEndpoint, store: store);
      await accounts.connectGoogleOnDevice(
          reconnect: (await accounts.list()).single);
      expect((await accounts.list()).single.config, {'useProxy': false});
      expect(server.viaProxy, isEmpty, reason: '账号关着「走代理」，探测 Drive 的请求直连');
      final provider = await accounts.providerFor(id) as GoogleDriveProvider;
      expect(await provider.account(), _account);
      expect(server.viaProxy, isEmpty);
    });

    test('「用作同步位置」开关不会冲掉「走代理」；WebDAV 的地址等配置也留着', () async {
      final accounts = repo(() => const ProxySettings());
      await fixture.core.call(CoreMethods.accountUpsert, {
        'kind': 'webdav',
        'identity': 'https://dav.example.com/|alice',
        'displayName': 'NAS',
        'config': {
          'baseUrl': 'https://dav.example.com/',
          'allowCleartext': false,
          'certFingerprint': '',
          'useProxy': false,
        },
      });
      final webdav = (await accounts.list()).single;
      expect(webdav.useProxy, isFalse);
      await accounts.setUseProxy(webdav, true);
      final toggled = (await accounts.list()).single;
      expect(toggled.config, {
        'baseUrl': 'https://dav.example.com/',
        'allowCleartext': false,
        'certFingerprint': '',
        'useProxy': true,
      });
      await accounts.setUseForSync(toggled, false);
      final synced = (await accounts.list()).single;
      expect(synced.useForSync, isFalse);
      expect(synced.useProxy, isTrue);
    });

    test('WebDAV 账号开了「走代理」：它的请求也真的经过代理', () async {
      final store = MemoryCredentialStore();
      final id = (await fixture.core.call(CoreMethods.accountUpsert, {
        'kind': 'webdav',
        'identity': 'http://$_unreachable/dav/|alice',
        'displayName': 'NAS',
        'config': {
          'baseUrl': 'http://$_unreachable/dav/',
          'allowCleartext': true,
          'useProxy': true,
        },
      }))['id'] as String;
      await store.write(id, (username: 'alice', password: 'pw'));
      final accounts = repo(server.manualProxy, store: store);
      final provider = await accounts.providerFor(id) as WebDavProvider;
      await provider.ensureAuthorized();
      expect(server.viaProxy.map((r) => r.method), ['PROPFIND']);
      expect(server.viaProxy.single.target, contains('$_unreachable/dav/'));

      await accounts.setUseProxy((await accounts.list()).single, false);
      final direct = await accounts.providerFor(id) as WebDavProvider;
      await expectLater(
          direct.ensureAuthorized().timeout(const Duration(seconds: 30)),
          throwsA(isA<StorageException>()));
      expect(server.viaProxy, hasLength(1));
    });

    test('桌面授权换令牌的请求按传进来的 findProxy 走；不传 = 直连', () async {
      final rules = ProxyRules(
          settings: server.manualProxy, system: () => SystemProxy.disabled);
      const client = (id: 'test.apps.googleusercontent.com', secret: 's');
      final viaProxy = GoogleDesktopAuth(client,
          tokenEndpoint: Uri.parse('http://$_unreachable/token'),
          findProxy: rules.findProxy);
      expect((await viaProxy.refresh('r')).accessToken, 'access');
      expect(
          server.viaProxy.map((r) => r.target), ['http://$_unreachable/token']);

      final direct = GoogleDesktopAuth(client,
          tokenEndpoint: Uri.parse('http://$_unreachable/token'));
      await expectLater(
          direct.refresh('r').timeout(const Duration(seconds: 30)),
          throwsA(isA<StorageException>()));
      expect(server.requests, hasLength(1));
    });

    test('代理要用户名密码：地址里的 %40 解码成密码里的 @，随请求发给代理', () async {
      const withPassword = ProxySettings(
          mode: ProxyMode.manual,
          // 密码是 p@ss。指令里因此有两个 @：HttpClient 按最后一个拆。
          url: 'http://alice:p%40ss@127.0.0.1:1');
      final rules = ProxyRules(
          settings: () => withPassword, system: () => SystemProxy.disabled);
      const client = (id: 'test.apps.googleusercontent.com', secret: 's');
      final viaProxy = GoogleDesktopAuth(client,
          tokenEndpoint: Uri.parse('http://$_unreachable/token'),
          findProxy: (uri) {
        final address = rules.decide(uri).address!;
        return ProxyAddress(
          host: '127.0.0.1',
          port: server.server.port,
          username: address.username,
          password: address.password,
        ).directive;
      });
      expect((await viaProxy.refresh('r')).accessToken, 'access');
      expect(server.viaProxy.single.proxyAuthorization,
          'Basic ${base64Encode(ascii.encode('alice:p@ss'))}');
    });
  });
}
