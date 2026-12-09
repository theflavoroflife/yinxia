// design.md §19.4：账号查库、凭证访问和每个账号的连接池。Google 账号有两条
// 授权路：桌面和 iOS 是 OAuth JSON + refresh token（§19.6 桌面流程；iOS 的授权页
// 换成系统授权窗口，§20.4 落地注），Android 是 Google Play 服务现发访问令牌
// （§19.6 AuthorizationClient）——构造时传不传 googlePlay 决定走哪条，文件夹选择、
// 扫描、媒体代理两边共用。百度网盘是设备码授权（§19.5.3 落地注），三个平台同一条
// 路，应用配置来自构建期。
import 'dart:convert';
import 'dart:io';

import '../../core/ffi/core_client.dart';
import '../../core/ffi/core_methods.dart';
import '../../core/models/account.dart';
import 'baidu_auth.dart';
import 'baidu_provider.dart';
import 'build_secrets.dart';
import 'credential_store.dart';
import 'gdrive_provider.dart';
import 'google_auth.dart';
import 'http_factory.dart';
import 'root_uri.dart';
import 'storage_provider.dart';
import 'webdav_provider.dart';

class AccountRepository {
  AccountRepository(this._core, this._credentials,
      {GoogleTokenSource? googlePlay,
      GoogleAuthorizationPrompt? authorizationPrompt,
      Uri? driveEndpoint,
      Uri? googleTokenEndpoint,
      BaiduApp? baiduApp,
      Uri? baiduOauthEndpoint,
      Uri? baiduEndpoint,
      Uri? baiduLocateEndpoint})
      : _googlePlay = googlePlay,
        _authorizationPrompt = authorizationPrompt,
        _driveEndpoint = driveEndpoint,
        _googleTokenEndpoint = googleTokenEndpoint,
        _baiduApp = baiduApp ?? BaiduApp.environment,
        _baiduOauthEndpoint = baiduOauthEndpoint,
        _baiduEndpoint = baiduEndpoint,
        _baiduLocateEndpoint = baiduLocateEndpoint;

  /// 生产环境用的那一份：Android 上 Google 授权走 Google Play 服务；iOS 上授权页
  /// 用系统的授权窗口弹（不用 openBrowser）；其他平台走桌面 OAuth（系统浏览器）。
  /// 百度网盘的应用配置来自构建期 dart-define。
  factory AccountRepository.production(
          CoreClient core, CredentialStore credentials) =>
      AccountRepository(core, credentials,
          googlePlay: Platform.isAndroid ? GooglePlayAuth() : null,
          authorizationPrompt:
              Platform.isIOS ? SystemAuthorization().present : null);

  final CoreClient _core;
  final CredentialStore _credentials;
  final GoogleTokenSource? _googlePlay;

  /// iOS 上非空：Google 授权页由系统授权窗口弹出来（SystemAuthorization）。
  final GoogleAuthorizationPrompt? _authorizationPrompt;

  /// Google 换令牌的接口地址；测试指向本地 HttpServer，生产留空走 Google。
  final Uri? _googleTokenEndpoint;

  /// Drive 接口地址；测试指向本地 HttpServer，生产留空走 Google。
  final Uri? _driveEndpoint;

  /// 百度网盘的应用配置（AppKey / SecretKey / 应用名）；没带的构建为 null，
  /// 界面据此禁用「连接百度网盘」。下面三个地址同 _driveEndpoint。
  final BaiduApp? _baiduApp;
  final Uri? _baiduOauthEndpoint;
  final Uri? _baiduEndpoint;
  final Uri? _baiduLocateEndpoint;
  final _providers = <String, StorageProvider>{};

  /// 这台设备上 Google 授权由 Google Play 服务完成（Android）。
  bool get onDeviceGoogle => _googlePlay != null;

  /// 这台设备上 Google 授权页由系统授权窗口弹出来（iOS）：流程和桌面一样，只是
  /// 不开浏览器。
  bool get inAppGoogle => _authorizationPrompt != null;

  /// 这个构建能不能连百度网盘。
  bool get baiduConfigured => _baiduApp != null;

  /// 能不能连 Google Drive：桌面恒可以；Android 要有 Google Play 服务。
  Future<bool> googleDriveAvailable() async =>
      await _googlePlay?.available() ?? true;

  Future<List<StorageAccount>> list() async {
    final data = await _core.call(CoreMethods.accountList);
    return [
      for (final json in data['accounts'] as List)
        StorageAccount.fromJson(json as Map<String, dynamic>)
    ];
  }

  Future<String> connect({
    required String address,
    required String name,
    required StorageCredential credential,
    required bool allowCleartext,
  }) async {
    final base = webDavBase(address);
    final identity = '$base|${credential.username}';
    final existing = (await list())
        .where((a) => a.kind == 'webdav' && a.identity == identity)
        .firstOrNull;
    final pin = existing?.config['certFingerprint'] as String? ?? '';
    var observed = pin;
    final probe = WebDavProvider(
        base: base,
        username: credential.username,
        password: credential.password,
        allowCleartext: allowCleartext,
        client: storageHttpClient(
            fingerprint: pin,
            trustFirst: base.scheme == 'https' && pin.isEmpty,
            onFingerprint: (fingerprint) => observed = fingerprint));
    try {
      await probe.ensureAuthorized();
    } finally {
      probe.close();
    }

    final data = await _core.call(CoreMethods.accountUpsert, {
      if (existing != null) 'id': existing.id,
      'kind': 'webdav',
      'identity': identity,
      'displayName': name.trim().isEmpty ? base.host : name.trim(),
      'useForSync': existing?.useForSync ?? true,
      'config': {
        'baseUrl': '$base',
        'allowCleartext': allowCleartext,
        'certFingerprint': observed
      },
    });
    final id = data['id'] as String;
    try {
      await _credentials.write(id, credential);
    } catch (_) {
      if (existing == null) {
        await _core.call(CoreMethods.accountRemove, {'id': id});
      }
      rethrow;
    }
    _providers.remove(id)?.close();
    return id;
  }

  /// 桌面和 iOS：选 OAuth JSON、走 GoogleDesktopAuth 那套流程拿 refresh token，
  /// 拿它问 Drive 是哪个账号，然后落账号。[openBrowser] 是桌面开授权页的办法，iOS
  /// 上不用（授权页由系统授权窗口弹，见 inAppGoogle）。[reconnect] 是「重新授权」的
  /// 那个账号：换了账号会被拒绝，和 Android 一致。
  Future<String> connectGoogle(
      GoogleClient client, Future<void> Function(Uri) openBrowser,
      {StorageAccount? reconnect}) async {
    final auth = GoogleDesktopAuth(client, tokenEndpoint: _googleTokenEndpoint);
    final session = await (inAppGoogle
        ? auth.authorizeWith(_authorizationPrompt!,
            loginHint: reconnect?.identity)
        : auth.authorize(openBrowser, loginHint: reconnect?.identity));
    final probe = GoogleDriveProvider(
        ({required forceRefresh}) async => session.accessToken,
        endpoint: _driveEndpoint);
    final ({String email, String name}) identity;
    try {
      identity = await probe.account();
    } finally {
      probe.close();
    }
    if (reconnect != null && reconnect.identity != identity.email) {
      throw const StorageException(
          StorageErrorCode.authRequired, '请选择原来的 Google 账号');
    }
    final existing = (await list())
        .where((a) => a.kind == 'gdrive' && a.identity == identity.email)
        .firstOrNull;
    final result = await _core.call(CoreMethods.accountUpsert, {
      if (existing != null) 'id': existing.id,
      'kind': 'gdrive',
      'identity': identity.email,
      'displayName': identity.name,
      'useForSync': existing?.useForSync ?? true,
    });
    final id = result['id'] as String;
    try {
      await _saveGoogle(id, client, session.refreshToken);
    } catch (_) {
      if (existing == null) {
        await _core.call(CoreMethods.accountRemove, {'id': id});
      }
      throw const StorageException(
          StorageErrorCode.authRequired, 'Google 授权已完成，但无法将凭证保存到系统凭证库');
    }
    _providers.remove(id)?.close();
    _providers[id] =
        _googleProvider(id, client, session.refreshToken, session: session);
    return id;
  }

  /// Android：向 Google Play 服务要一个访问令牌（原生侧弹账号选择和授权页），
  /// 拿它问 Drive 是哪个账号，然后和桌面一样落账号。不需要 OAuth JSON。
  /// [reconnect] 是「重新授权」的那个账号：换了账号会被拒绝，和桌面一致。
  Future<String> connectGoogleOnDevice({StorageAccount? reconnect}) async {
    final source = _googlePlay;
    if (source == null) {
      throw const StorageException(
          StorageErrorCode.unsupported, '这台设备不支持 Google Play 服务授权');
    }
    final session = await source.token(forceRefresh: false);
    final probe = GoogleDriveProvider(
        ({required forceRefresh}) async => session.accessToken,
        endpoint: _driveEndpoint);
    final ({String email, String name}) identity;
    try {
      identity = await probe.account();
    } finally {
      probe.close();
    }
    if (reconnect != null && reconnect.identity != identity.email) {
      throw const StorageException(
          StorageErrorCode.authRequired, '请选择原来的 Google 账号');
    }
    final existing = (await list())
        .where((a) => a.kind == 'gdrive' && a.identity == identity.email)
        .firstOrNull;
    final result = await _core.call(CoreMethods.accountUpsert, {
      if (existing != null) 'id': existing.id,
      'kind': 'gdrive',
      'identity': identity.email,
      'displayName': identity.name,
      'useForSync': existing?.useForSync ?? true,
    });
    final id = result['id'] as String;
    try {
      // 占位凭证：providerFor 靠它知道这个账号在本机授权过。令牌每次由
      // Google Play 服务现取，不落盘。
      await _credentials.write(id, (username: googlePlayUser, password: '{}'));
    } catch (_) {
      if (existing == null) {
        await _core.call(CoreMethods.accountRemove, {'id': id});
      }
      throw const StorageException(
          StorageErrorCode.authRequired, 'Google 授权已完成，但无法在本机保存授权记录');
    }
    _providers.remove(id)?.close();
    _providers[id] = _googlePlayProvider(id, source, session: session);
    return id;
  }

  Future<void> reconnectGoogle(
      StorageAccount account, Future<void> Function(Uri) openBrowser) async {
    final credential = await _credentials.read(account.id);
    // 占位凭证（另一台设备上授权的）在这里没有 client id 可用。
    if (credential == null || credential.username == googlePlayUser) {
      throw const StorageException(
          StorageErrorCode.authRequired, '请用桌面 OAuth JSON 重新连接');
    }
    await connectGoogle(_googleClient(credential), openBrowser,
        reconnect: account);
  }

  GoogleClient _googleClient(StorageCredential credential) {
    final saved = jsonDecode(credential.password) as Map<String, dynamic>;
    return (id: credential.username, secret: saved['secret'] as String);
  }

  /// 凭证里连授权时的 scope 一起记：refresh token 只带那几项，以后要靠它判断
  /// 这个账号能不能写应用数据目录（投递箱同步）。
  Future<void> _saveGoogle(String id, GoogleClient client, String refresh,
          {List<String> scopes = googleDriveScopes}) =>
      _credentials.write(id, (
        username: client.id,
        password: jsonEncode({
          'secret': client.secret,
          'refresh': refresh,
          'scopes': scopes,
        }),
      ));

  /// 升级前存的凭证没有 `scopes`：那时只申请了 drive.readonly。
  static bool _canWriteAppData(Map<String, dynamic> saved) =>
      (saved['scopes'] as List?)?.contains(googleDriveScopes.last) ?? false;

  GoogleDriveProvider _googleProvider(
      String id, GoogleClient client, String refresh,
      {GoogleSession? session, bool canWrite = true}) {
    final auth = GoogleDesktopAuth(client, tokenEndpoint: _googleTokenEndpoint);
    Future<GoogleSession>? pending;
    Future<GoogleSession> renew() async {
      final token = await auth.refresh(refresh);
      if (token.refreshToken != refresh) {
        await _saveGoogle(id, client, token.refreshToken,
            scopes: canWrite ? googleDriveScopes : const []);
        refresh = token.refreshToken;
      }
      return session = token;
    }

    return GoogleDriveProvider(({required forceRefresh}) async {
      if (!forceRefresh &&
          session != null &&
          session!.expires
              .isAfter(DateTime.now().add(const Duration(minutes: 1)))) {
        return session!.accessToken;
      }
      final flight = pending ??= renew();
      try {
        return (await flight).accessToken;
      } finally {
        if (identical(pending, flight)) pending = null;
      }
    }, endpoint: _driveEndpoint, canWrite: canWrite);
  }

  /// Android 的 GoogleDriveProvider：令牌由 Google Play 服务现取，本地只
  /// 缓存到过期前一分钟；过期或被 Drive 拒掉（forceRefresh）时带着旧令牌
  /// 再要一个，同一时刻只发一次请求。
  GoogleDriveProvider _googlePlayProvider(String id, GoogleTokenSource source,
      {GoogleAccessToken? session}) {
    Future<GoogleAccessToken>? pending;
    return GoogleDriveProvider(({required forceRefresh}) async {
      if (!forceRefresh &&
          session != null &&
          session!.expires
              .isAfter(DateTime.now().add(const Duration(minutes: 1)))) {
        return session!.accessToken;
      }
      final stale = session?.accessToken;
      final flight = pending ??=
          source.token(forceRefresh: forceRefresh, staleToken: stale);
      try {
        session = await flight;
        return session!.accessToken;
      } finally {
        if (identical(pending, flight)) pending = null;
      }
    }, endpoint: _driveEndpoint);
  }

  /// 百度网盘设备码授权（design.md §19.5.3 落地注）。[onCode] 拿到用户码后
  /// 交给界面显示；[openBrowser] 打开授权页；[cancelled] 在授权对话框关掉后
  /// 为 true，轮询随之停止。[reconnect] 是「重新授权」的那个账号：换了账号
  /// （uk 不同）会被拒绝，和 Google 一致。
  Future<String> connectBaidu(
      {required void Function(BaiduDeviceCode code) onCode,
      required Future<void> Function(Uri verification) openBrowser,
      required bool Function() cancelled,
      StorageAccount? reconnect}) async {
    final app = _baiduApp;
    if (app == null) {
      throw const StorageException(
          StorageErrorCode.unsupported, '此构建未配置百度网盘应用');
    }
    final auth = BaiduAuth(app, oauthEndpoint: _baiduOauthEndpoint);
    final code = await auth.requestDeviceCode();
    onCode(code);
    await openBrowser(code.verificationUri);
    var session = await auth.waitForApproval(code, cancelled: cancelled);
    final probe = BaiduProvider(
        (({required forceRefresh}) async => session.accessToken),
        appName: app.appName,
        endpoint: _baiduEndpoint,
        locateEndpoint: _baiduLocateEndpoint);
    final ({String uk, String name}) identity;
    try {
      identity = await probe.account();
    } finally {
      probe.close();
    }
    if (reconnect != null && reconnect.identity != identity.uk) {
      throw const StorageException(
          StorageErrorCode.authRequired, '请用原来的百度网盘账号授权');
    }
    final existing = (await list())
        .where((a) => a.kind == 'baidu' && a.identity == identity.uk)
        .firstOrNull;
    final result = await _core.call(CoreMethods.accountUpsert, {
      if (existing != null) 'id': existing.id,
      'kind': 'baidu',
      'identity': identity.uk,
      'displayName': identity.name,
      'useForSync': existing?.useForSync ?? true,
      'config': {'appName': app.appName},
    });
    final id = result['id'] as String;
    try {
      await _saveBaidu(id, session);
    } catch (_) {
      if (existing == null) {
        await _core.call(CoreMethods.accountRemove, {'id': id});
      }
      throw const StorageException(
          StorageErrorCode.authRequired, '百度网盘授权已完成，但无法将凭证保存到系统凭证库');
    }
    _providers.remove(id)?.close();
    final provider = _baiduProvider(id, app, session: session);
    _providers[id] = provider;
    // 新注册的应用第一次用时应用目录可能还不存在：顺手建好，之后列目录 /
    // 同步才不会报「不存在」。建不了（空间满、没权限）不算授权失败，等真正
    // 用到时再报。
    try {
      await provider.mkdirs('');
    } on StorageException {
      // 见上。
    }
    return id;
  }

  /// 百度账号的凭证：密码字段是一段 JSON（访问令牌、刷新令牌、访问令牌的
  /// 过期时刻）。AppKey / SecretKey 不在这里，来自构建期。
  Future<void> _saveBaidu(String id, BaiduSession session) =>
      _credentials.write(id, (
        username: baiduUser,
        password: jsonEncode({
          'access': session.accessToken,
          'refresh': session.refreshToken,
          'expiresAt': session.expires.millisecondsSinceEpoch,
        }),
      ));

  static BaiduSession? _baiduSession(StorageCredential credential) {
    try {
      final saved = jsonDecode(credential.password) as Map<String, dynamic>;
      final access = saved['access'];
      final refresh = saved['refresh'];
      final expiresAt = saved['expiresAt'];
      if (access is! String || refresh is! String) return null;
      return (
        accessToken: access,
        refreshToken: refresh,
        expires: expiresAt is int
            ? DateTime.fromMillisecondsSinceEpoch(expiresAt)
            : DateTime.fromMillisecondsSinceEpoch(0)
      );
    } on FormatException {
      return null;
    }
  }

  /// 百度的 BaiduProvider：访问令牌过期前一小时起用 refresh_token 换新的。
  /// refresh_token 只能用一次——换到新的先落盘再返回（§19.6）；续期失败时
  /// 旧的已经作废，直接报需要重新授权，不拿旧的再试。同一时刻只发一次。
  BaiduProvider _baiduProvider(String id, BaiduApp app,
      {BaiduSession? session}) {
    final auth = BaiduAuth(app, oauthEndpoint: _baiduOauthEndpoint);
    Future<BaiduSession>? pending;
    Future<BaiduSession> renew() async {
      final refresh = session?.refreshToken;
      if (refresh == null || refresh.isEmpty) {
        throw const StorageException(
            StorageErrorCode.authRequired, '百度网盘需要重新授权');
      }
      final token = await auth.refresh(refresh);
      await _saveBaidu(id, token);
      return session = token;
    }

    return BaiduProvider(({required forceRefresh}) async {
      if (!forceRefresh &&
          session != null &&
          session!.expires
              .isAfter(DateTime.now().add(const Duration(hours: 1)))) {
        return session!.accessToken;
      }
      final flight = pending ??= renew();
      try {
        return (await flight).accessToken;
      } finally {
        if (identical(pending, flight)) pending = null;
      }
    },
        appName: app.appName,
        endpoint: _baiduEndpoint,
        locateEndpoint: _baiduLocateEndpoint);
  }

  Future<StorageProvider> providerFor(String id) async {
    if (_providers[id] case final provider?) return provider;
    final account = (await list()).where((a) => a.id == id).firstOrNull;
    final credential = account == null ? null : await _credentials.read(id);
    if (account == null || credential == null) {
      throw const StorageException(StorageErrorCode.authRequired, '音乐源需要在本机授权');
    }
    if (account.kind == 'gdrive') {
      final play = _googlePlay;
      // 占位凭证只配 Google Play 服务。换过设备的库（手机上授权的账号搬到
      // 电脑上）两边对不上，让用户重新授权，别拿桌面 OAuth 去解 '{}'。
      if (credential.username == googlePlayUser) {
        if (play == null) {
          throw const StorageException(
              StorageErrorCode.authRequired, '这个 Google 账号是在另一台设备上授权的，请重新授权');
        }
        return _providers.putIfAbsent(id, () => _googlePlayProvider(id, play));
      }
      final client = _googleClient(credential);
      final saved = jsonDecode(credential.password) as Map<String, dynamic>;
      return _providers.putIfAbsent(
          id,
          () => _googleProvider(id, client, saved['refresh'] as String,
              canWrite: _canWriteAppData(saved)));
    }
    if (account.kind == 'baidu') {
      final app = _baiduApp;
      final session = _baiduSession(credential);
      if (app == null || session == null) {
        throw const StorageException(
            StorageErrorCode.authRequired, '百度网盘需要重新授权');
      }
      return _providers.putIfAbsent(
          id, () => _baiduProvider(id, app, session: session));
    }
    if (account.kind != 'webdav') {
      throw const StorageException(StorageErrorCode.unsupported, '不支持该音乐源');
    }
    return _providers.putIfAbsent(
        id,
        () => WebDavProvider(
              base: webDavBase(account.config['baseUrl'] as String),
              username: credential.username,
              password: credential.password,
              allowCleartext: account.config['allowCleartext'] == true,
              client: storageHttpClient(
                  fingerprint:
                      account.config['certFingerprint'] as String? ?? ''),
            ));
  }

  Future<String> addFolder(StorageAccount account, String path,
      {String? locator}) async {
    if (account.kind == 'gdrive') {
      final provider = await providerFor(account.id) as GoogleDriveProvider;
      final folder = await provider.folder(locator ?? 'root');
      final id = folder.locator!;
      final result = await _core.call(CoreMethods.libraryAddRoot, {
        'kind': 'gdrive',
        'accountId': account.id,
        'path': 'gdrive://folder/$id',
        'locator': id,
        'displayName': folder.name,
      });
      return result['rootId'] as String;
    }
    if (account.kind == 'baidu') {
      // 路径是相对应用目录 /apps/<应用名> 的子路径（用户在对话框里从应用根
      // 往下点出来的）：开放平台只让看这一层，locator 就存这个相对路径。
      final result = await _core.call(CoreMethods.libraryAddRoot, {
        'kind': 'baidu',
        'accountId': account.id,
        'path': baiduRootUri(account.identity, path),
        'locator': path,
        'displayName':
            path.isEmpty ? account.displayName : path.split('/').last,
      });
      return result['rootId'] as String;
    }
    final base = webDavBase(account.config['baseUrl'] as String);
    final result = await _core.call(CoreMethods.libraryAddRoot, {
      'kind': account.kind,
      'accountId': account.id,
      'path': webDavRootUri(base, path),
      'locator': path,
      'displayName': path.isEmpty ? account.displayName : path.split('/').last,
    });
    return result['rootId'] as String;
  }

  /// 「用作同步位置」开关（design.md §19.14）。`account.upsert` 是整行覆盖，
  /// 所以把现有字段原样再发一遍、只换 useForSync。
  Future<void> setUseForSync(StorageAccount account, bool value) async {
    await _core.call(CoreMethods.accountUpsert, {
      'id': account.id,
      'kind': account.kind,
      'identity': account.identity,
      'displayName': account.displayName,
      'config': account.config,
      'useForSync': value,
    });
  }

  Future<void> remove(String id) async {
    // Android：Google Play 服务那边的授权也撤掉，否则下次点「连接」会不声不响
    // 地回到同一个账号。尽力而为，失败不影响下面的本地删除。
    final account = (await list()).where((a) => a.id == id).firstOrNull;
    if (account != null && account.kind == 'gdrive') {
      await _googlePlay?.revoke(account.identity);
    }
    await _credentials.delete(id);
    _providers.remove(id)?.close();
    await _core.call(CoreMethods.accountRemove, {'id': id});
  }

  void close() {
    for (final provider in _providers.values) {
      provider.close();
    }
    _providers.clear();
  }
}
