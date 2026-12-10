// design.md §19.5.3 / §19.6：AccountRepository 走设备码连百度网盘——落账号和
// 凭证、应用目录顺手建好、换账号被拒、访问令牌过期用 refresh_token 续（新的
// refresh_token 先落盘）、续不了要重新授权、添加文件夹的根路径。授权和网盘
// 都是回环假服务，账号库是真的 libyinxia_core.dll。
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:yinxia/core/ffi/core_methods.dart';
import 'package:yinxia/core/models/account.dart';
import 'package:yinxia/features/sources/account_repository.dart';
import 'package:yinxia/features/sources/baidu_auth.dart';
import 'package:yinxia/features/sources/baidu_provider.dart';
import 'package:yinxia/features/sources/build_secrets.dart';
import 'package:yinxia/features/sources/credential_store.dart';
import 'package:yinxia/features/sources/root_uri.dart';
import 'package:yinxia/features/sources/storage_provider.dart';

import '../../core_test_util.dart';
import 'fake_baidu_oauth.dart';
import 'fake_pan_server.dart';

void main() {
  group('AccountRepository / 百度网盘',
      skip: coreLibraryAvailable ? null : kNoCoreLibraryReason, () {
    late CoreFixture fixture;
    late FakePanServer pan;
    late FakeBaiduOAuth oauth;
    late MemoryCredentialStore store;

    const app = BaiduApp(appKey: 'key', secretKey: 'secret', appName: 'yinxia');

    setUp(() async {
      fixture = await CoreFixture.open();
      pan = await FakePanServer.start('yinxia');
      // 假授权服务发的令牌是 access-<编号>，网盘这边都认。
      pan.validTokens.addAll(['access-1', 'access-2', 'access-3']);
      oauth = await FakeBaiduOAuth.start();
      store = MemoryCredentialStore();
    });

    tearDown(() async {
      await pan.close();
      await oauth.close();
    });

    AccountRepository repo({BaiduApp? baiduApp = app}) =>
        AccountRepository(fixture.core, store,
            baiduApp: baiduApp,
            baiduOauthEndpoint: oauth.endpoint,
            baiduEndpoint: pan.endpoint,
            baiduLocateEndpoint: pan.endpoint);

    /// 走一遍设备码授权：申请后让假服务「批准」，再等轮询拿到令牌。
    Future<String> connect(AccountRepository accounts,
        {StorageAccount? reconnect}) async {
      final codes = <String>[];
      final opened = <Uri>[];
      // 轮询第一下之前先把「用户已在网页上确认」摆好。
      final pending = accounts.connectBaidu(
          onCode: (code) => codes.add(code.userCode),
          openBrowser: (uri) async => opened.add(uri),
          cancelled: () => false,
          reconnect: reconnect);
      oauth.approved = true;
      final id = await pending;
      expect(codes, ['ABCD1234']);
      expect(opened.single.toString(), 'https://openapi.baidu.com/device');
      return id;
    }

    test('没带应用配置的构建：连不了，入口标记为不支持', () async {
      final accounts = repo(baiduApp: null);
      expect(accounts.baiduConfigured, isFalse);
      await expectLater(
          accounts.connectBaidu(
              onCode: (_) {},
              openBrowser: (_) async {},
              cancelled: () => false),
          throwsA(isA<StorageException>()
              .having((e) => e.code, 'code', StorageErrorCode.unsupported)));
      expect(oauth.queries, isEmpty, reason: '没发任何请求');
    });

    test('连接：设备码 → 令牌 → 按 uk 落账号，凭证里是令牌 JSON，应用目录建好', () async {
      final accounts = repo();
      expect(accounts.baiduConfigured, isTrue);
      final id = await connect(accounts);
      final linked = await accounts.list();
      expect(linked.single.kind, 'baidu');
      expect(linked.single.id, id);
      expect(linked.single.identity, '123456');
      expect(linked.single.displayName, '小明');
      expect(linked.single.config, {'appName': 'yinxia', 'useProxy': false});
      final credential = (await store.read(id))!;
      expect(credential.username, baiduUser);
      final saved = jsonDecode(credential.password) as Map<String, dynamic>;
      expect(saved['access'], 'access-1');
      expect(saved['refresh'], 'refresh-1');
      expect(saved['expiresAt'], isA<int>());
      // 连接时顺手把应用目录建出来（假服务里已存在 → -8，当成功）。
      expect(
          pan.requests.where((r) => r.contains('method=create')), isNotEmpty);
      // providerFor 给的就是连接时那一个缓存的 provider，能直接用。
      final provider = await accounts.providerFor(id) as BaiduProvider;
      expect(identical(provider, await accounts.providerFor(id)), isTrue);
      expect(await provider.list(''), isEmpty);
    });

    test('重新授权时换了账号（uk 不同）会被拒绝，原账号不动', () async {
      final accounts = repo();
      final id = await connect(accounts);
      pan.uk = 999;
      oauth.approved = false;
      await expectLater(
          connect(accounts, reconnect: (await accounts.list()).single),
          throwsA(isA<StorageException>()
              .having((e) => e.code, 'code', StorageErrorCode.authRequired)
              .having((e) => e.message, 'message', '请用原来的百度网盘账号授权')));
      expect((await accounts.list()).map((a) => a.id), [id]);
    });

    test('换一台「设备」（新仓库）：凭证里的令牌被拒就用 refresh_token 续，新令牌先落盘', () async {
      final accounts = repo();
      final id = await connect(accounts);
      accounts.close();
      // 网盘改口只认第二次发的令牌：手里的 access-1 会先被 -6。
      pan.validTokens
        ..clear()
        ..add('access-2');
      final fresh = repo();
      final provider = await fresh.providerFor(id) as BaiduProvider;
      expect(await provider.list(''), isEmpty);
      expect(
          oauth.queries
              .where((q) => q['grant_type'] == 'refresh_token')
              .single['refresh_token'],
          'refresh-1');
      final saved =
          jsonDecode((await store.read(id))!.password) as Map<String, dynamic>;
      expect(saved['access'], 'access-2');
      expect(saved['refresh'], 'refresh-2',
          reason: '新的 refresh_token 只能用一次，必须换到手就存');
      // 续过之后缓存的令牌直接可用，不再续。
      await provider.list('');
      expect(oauth.queries.where((q) => q['grant_type'] == 'refresh_token'),
          hasLength(1));
    });

    test('refresh_token 续不了：报需要重新授权，不拿旧的再试', () async {
      final accounts = repo();
      final id = await connect(accounts);
      accounts.close();
      pan.validTokens
        ..clear()
        ..add('access-2');
      oauth.refreshError = 'invalid_grant';
      final fresh = repo();
      final provider = await fresh.providerFor(id) as BaiduProvider;
      await expectLater(
          provider.list(''),
          throwsA(isA<StorageException>()
              .having((e) => e.code, 'code', StorageErrorCode.authRequired)
              .having((e) => e.message, 'message', contains('重新授权'))));
      expect(oauth.queries.where((q) => q['grant_type'] == 'refresh_token'),
          hasLength(1));
    });

    test('凭证坏了（不是令牌 JSON）：providerFor 要求重新授权', () async {
      final accounts = repo();
      final id = await connect(accounts);
      await store.write(id, (username: baiduUser, password: 'not json'));
      final fresh = repo();
      await expectLater(
          fresh.providerFor(id),
          throwsA(isA<StorageException>()
              .having((e) => e.code, 'code', StorageErrorCode.authRequired)));
    });

    test('添加文件夹：根路径 baidu://<uk>/<相对应用目录的子路径>，locator 是子路径', () async {
      final accounts = repo();
      await connect(accounts);
      pan.put('Music/华语/a.mp3', [1, 2, 3]);
      final account = (await accounts.list()).single;
      final music = await accounts.addFolder(account, 'Music');
      final whole = await accounts.addFolder(account, '');
      final roots =
          (await fixture.core.call(CoreMethods.libraryRoots))['items'] as List;
      final byId = {for (final r in roots) r['id'] as String: r};
      expect(byId[music]!['path'], 'baidu://123456/Music');
      expect(byId[music]!['locator'], 'Music');
      expect(byId[music]!['displayName'], 'Music');
      expect(byId[whole]!['path'], 'baidu://123456');
      expect(byId[whole]!['locator'], '');
      expect(byId[whole]!['displayName'], '小明', reason: '应用根本身用账号名');
      expect(byId[music]!['priority'], 40);
    });

    test('移除账号：凭证和缓存的连接一起清掉', () async {
      final accounts = repo();
      final id = await connect(accounts);
      await accounts.remove(id);
      expect(await store.read(id), isNull);
      expect(await accounts.list(), isEmpty);
    });
  });

  group('baiduRootUri', () {
    test('应用根没有尾斜杠；子路径按段百分号编码，和核心的校验一致', () {
      expect(baiduRootUri('123456', ''), 'baidu://123456');
      expect(baiduRootUri('123456', 'Music'), 'baidu://123456/Music');
      expect(baiduRootUri('123456', 'Music/华语'),
          'baidu://123456/Music/%E5%8D%8E%E8%AF%AD');
      expect(baiduRootUri('123456', 'a b'), 'baidu://123456/a%20b');
    });

    test('非法子路径（空段、..、反斜杠）拒绝', () {
      for (final bad in ['Music/', '/Music', 'a//b', '..', 'a/..', 'a\\b']) {
        expect(() => baiduRootUri('123456', bad), throwsFormatException,
            reason: bad);
      }
    });
  });
}
