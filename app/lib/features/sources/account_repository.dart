// design.md §19.4：账号查库、凭证访问和每个账号的连接池。Google 账号全平台
// （Windows / Android / iOS）统一走 OAuth JSON + PKCE + refresh token（§19.6
// 桌面流程；iOS 授权页用系统授权窗口，§20.4 落地注；Android 切为系统浏览器 + 本机
// 回环回调，彻底摆脱 Google Play 服务版本和 APK 签名 SHA-1 限制）。构造仍保留可选
// `googlePlay` 参数以兼容老测试与显式接入。百度网盘是设备码授权（§19.5.3 落地注），
// 三个平台同一条路，应用配置来自构建期。
// 代理（design.md §19.2 #23，FR-7.7）：每个账号的连接走不走代理看它自己的
// useProxy（StorageAccount.useProxy），走的话按全局的「网络代理」设置走
//（ProxyRules，每次建连接时现读配置）。这里建的连接池一律自己指定 findProxy，
// 各 provider 缺省的直连只留给直接拿类来用的地方（用例）。
import 'dart:convert';
import 'dart:io';

import 'package:yinxia/l10n/yx_l10n.dart';

import '../../core/core_client.dart';
import '../../core/ffi/core_methods.dart';
import '../../core/models/account.dart';
import '../../core/net/proxy.dart';
import '../../platform/system_proxy.dart' show readSystemProxy;
import '../../platform/yx_platform.dart';
import 'baidu_auth.dart';
import 'baidu_provider.dart';
import 'build_secrets.dart';
import 'credential_store.dart';
import 'gdrive_provider.dart';
import 'google_auth.dart';
import 'http_factory.dart';
import 'icloud_provider.dart';
import 'root_uri.dart';
import 'storage_provider.dart';
import 'synology_provider.dart';
import 'webdav_provider.dart';

class AccountRepository {
  AccountRepository(this._core, this._credentials,
      {GoogleTokenSource? googlePlay,
      GoogleAuthorizationPrompt? authorizationPrompt,
      GoogleClient? builtInGoogleClient,
      Uri? driveEndpoint,
      Uri? googleTokenEndpoint,
      BaiduApp? baiduApp,
      Uri? baiduOauthEndpoint,
      Uri? baiduEndpoint,
      Uri? baiduLocateEndpoint,
      Uri? synologyDiscoveryEndpoint,
      Uri? synologyDirectBase,
      ProxyRules? proxyRules})
      : _proxy = proxyRules ??
            // 没指定：「跟随系统」且不读真注册表——用例里不受这台机器的代理
            // 设置影响（回环地址本来也一律直连）。
            ProxyRules(
                settings: () => const ProxySettings(),
                system: () => SystemProxy.disabled),
        _googlePlay = googlePlay,
        _authorizationPrompt = authorizationPrompt,
        _builtInGoogleClient =
            builtInGoogleClient ?? builtInGoogleDesktopClient,
        _driveEndpoint = driveEndpoint,
        _googleTokenEndpoint = googleTokenEndpoint,
        _baiduApp = baiduApp ?? BaiduApp.environment,
        _baiduOauthEndpoint = baiduOauthEndpoint,
        _baiduEndpoint = baiduEndpoint,
        _baiduLocateEndpoint = baiduLocateEndpoint,
        _synologyDiscoveryEndpoint = synologyDiscoveryEndpoint,
        _synologyDirectBase = synologyDirectBase;

  /// 生产环境用的那一份：Windows 与 Android 均走桌面 OAuth JSON + 系统浏览器 +
  /// 本机回环回调（不依赖 Google Play 服务与签名 SHA-1）；iOS 走同一份 OAuth JSON，
  /// 授权页用系统授权窗口弹（不用 openBrowser）。
  /// 百度网盘的应用配置来自构建期 dart-define。[proxySettings] 现读配置里的
  /// 「网络代理」，系统代理读 Windows 的注册表。
  factory AccountRepository.production(
          CoreClient core, CredentialStore credentials,
          {required ProxySettings Function() proxySettings}) =>
      AccountRepository(core, credentials,
          proxyRules:
              ProxyRules(settings: proxySettings, system: readSystemProxy),
          authorizationPrompt:
              YxPlatform.isIOS ? SystemAuthorization().present : null);

  final CoreClient _core;
  final CredentialStore _credentials;
  final ProxyRules _proxy;
  final GoogleTokenSource? _googlePlay;

  /// iOS 上非空：Google 授权页由系统授权窗口弹出来（SystemAuthorization）。
  final GoogleAuthorizationPrompt? _authorizationPrompt;

  /// 构建期内置的 Google 桌面 OAuth 客户端（GitHub Secrets / dart_defines.local.json）。
  final GoogleClient? _builtInGoogleClient;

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
  final Uri? _synologyDiscoveryEndpoint;
  final Uri? _synologyDirectBase;
  final _providers = <String, StorageProvider>{};

  /// 这台设备上 Google 授权由 Google Play 服务完成（Android）。
  bool get onDeviceGoogle => _googlePlay != null;

  /// 这台设备上 Google 授权页由系统授权窗口弹出来（iOS）：流程和桌面一样，只是
  /// 不开浏览器。
  bool get inAppGoogle => _authorizationPrompt != null;

  /// 构建期内置的 Google 桌面 OAuth 客户端；非空时连接 Google Drive 无需选 JSON。
  GoogleClient? get builtInGoogleClient => _builtInGoogleClient;

  /// 这个构建能不能连百度网盘。
  bool get baiduConfigured => _baiduApp != null;

  /// 能不能连 Google Drive：桌面恒可以；Android 要有 Google Play 服务。
  Future<bool> googleDriveAvailable() async =>
      await _googlePlay?.available() ?? true;

  /// 这个仓库建的连接池：走代理的账号按「网络代理」设置走，其余直连。
  /// 回环地址在 ProxyRules 里一律直连，所以用例里指向本机的假服务不受
  /// 这台机器代理设置的影响。
  HttpClient _httpClientFor(
          {required bool useProxy,
          String fingerprint = '',
          bool trustFirst = false,
          void Function(String)? onFingerprint}) =>
      storageHttpClient(
          fingerprint: fingerprint,
          trustFirst: trustFirst,
          onFingerprint: onFingerprint,
          findProxy: useProxy ? _proxy.findProxy : _direct);

  static String _direct(Uri _) => 'DIRECT';

  /// 连不上 Google 时代理这一层的提示（FR-7.7）：这个账号没开「走代理」、
  /// 或者设置里的地址有问题时告诉用户怎么改；没什么可说的（已经经过代理
  /// 连的）→ null。
  String? googleOfflineHint({required bool useProxy}) => _proxy.offlineHint(
      useProxy: useProxy, target: Uri.https('www.googleapis.com', '/'));

  /// 设置页「网络代理」卡片的状态行：拿 Google 的地址按现在的设置判一次。
  String proxyStatus() =>
      proxyStatusLine(_proxy.decide(Uri.https('www.googleapis.com', '/')));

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
    // 新账号缺省不走代理；重新连接的账号沿用它自己的开关。
    final useProxy = existing?.useProxy ?? false;
    final probe = WebDavProvider(
        base: base,
        username: credential.username,
        password: credential.password,
        allowCleartext: allowCleartext,
        client: _httpClientFor(
            useProxy: useProxy,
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
        'certFingerprint': observed,
        'useProxy': useProxy,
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

  /// 群晖 QuickConnect 只读音乐源（不写入、不作为同步位置）：
  /// 用 QuickConnect ID + 用户名 + 密码探测并登录 DSM FileStation，账号落库时
  /// useForSync 固定 false。
  Future<String> connectSynology({
    required String quickConnectId,
    required String displayName,
    required StorageCredential credential,
  }) async {
    final qcId = normalizeQuickConnectId(quickConnectId);
    final username = credential.username.trim();
    if (username.isEmpty || credential.password.isEmpty) {
      throw StorageException(
          StorageErrorCode.authRequired, yxTr('请输入群晖用户名和密码'));
    }
    final identity = '$qcId|$username';
    final existing = (await list())
        .where((a) => a.kind == 'synology' && a.identity == identity)
        .firstOrNull;
    final useProxy = existing?.useProxy ?? false;
    final probe = SynologyProvider(
      qcId: qcId,
      username: username,
      password: credential.password,
      // QuickConnect 涉及多个不同域名（global.quickconnect.to / cnc.quickconnect.cn /
      // *.quickconnect.cn），不能用单指纹 trustFirst 绑定，否则跨域名会被误拒。
      client: _httpClientFor(useProxy: useProxy, trustFirst: false),
      discoveryEndpoint: _synologyDiscoveryEndpoint,
      directBase: _synologyDirectBase,
    );
    try {
      await probe.ensureAuthorized();
    } finally {
      probe.close();
    }
    final data = await _core.call(CoreMethods.accountUpsert, {
      if (existing != null) 'id': existing.id,
      'kind': 'synology',
      'identity': identity,
      'displayName': displayName.trim().isEmpty ? qcId : displayName.trim(),
      'useForSync': false,
      'config': {
        'qcId': qcId,
        'useProxy': useProxy,
      },
    });
    final id = data['id'] as String;
    try {
      await _credentials.write(
        id,
        (username: username, password: credential.password),
      );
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
    // Google 登录：新账号缺省走代理（国内基本要代理才连得上），重新授权的
    // 账号按它自己的「走代理」开关来。
    final useProxy = reconnect?.useProxy ?? true;
    final auth = GoogleDesktopAuth(client,
        tokenEndpoint: _googleTokenEndpoint,
        findProxy: useProxy ? _proxy.findProxy : _direct);
    final session = await (inAppGoogle
        ? auth.authorizeWith(_authorizationPrompt!,
            loginHint: reconnect?.identity)
        : auth.authorize(openBrowser, loginHint: reconnect?.identity));
    final probe = GoogleDriveProvider(
        ({required forceRefresh}) async => session.accessToken,
        client: _httpClientFor(useProxy: useProxy),
        endpoint: _driveEndpoint);
    final ({String email, String name}) identity;
    try {
      identity = await probe.account();
    } finally {
      probe.close();
    }
    if (reconnect != null && reconnect.identity != identity.email) {
      throw StorageException(
          StorageErrorCode.authRequired, yxTr('请选择原来的 Google 账号'));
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
      // 库里已经有这个账号（别的设备同步过来的）时沿用它自己的开关。
      'config': {'useProxy': existing?.useProxy ?? true},
    });
    final id = result['id'] as String;
    try {
      await _saveGoogle(id, client, session.refreshToken);
    } catch (_) {
      if (existing == null) {
        await _core.call(CoreMethods.accountRemove, {'id': id});
      }
      throw StorageException(
          StorageErrorCode.authRequired, yxTr('Google 授权已完成，但无法将凭证保存到系统凭证库'));
    }
    _providers.remove(id)?.close();
    _providers[id] = _googleProvider(id, client, session.refreshToken,
        session: session, useProxy: existing?.useProxy ?? true);
    return id;
  }

  /// Android：向 Google Play 服务要一个访问令牌（原生侧弹账号选择和授权页），
  /// 拿它问 Drive 是哪个账号，然后和桌面一样落账号。不需要 OAuth JSON。
  /// [reconnect] 是「重新授权」的那个账号：换了账号会被拒绝，和桌面一致。
  Future<String> connectGoogleOnDevice({StorageAccount? reconnect}) async {
    final source = _googlePlay;
    if (source == null) {
      throw StorageException(
          StorageErrorCode.unsupported, yxTr('这台设备不支持 Google Play 服务授权'));
    }
    final session = await source.token(forceRefresh: false);
    final probe = GoogleDriveProvider(
        ({required forceRefresh}) async => session.accessToken,
        client: _httpClientFor(useProxy: reconnect?.useProxy ?? true),
        endpoint: _driveEndpoint);
    final ({String email, String name}) identity;
    try {
      identity = await probe.account();
    } finally {
      probe.close();
    }
    if (reconnect != null && reconnect.identity != identity.email) {
      throw StorageException(
          StorageErrorCode.authRequired, yxTr('请选择原来的 Google 账号'));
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
      // 和桌面一致：库里已经有这个账号时沿用它自己的「走代理」开关（不带的
      // 话核心会按 Google Drive 的缺省值补成「走」，用户关过的就被改回去）。
      'config': {'useProxy': existing?.useProxy ?? true},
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
      throw StorageException(
          StorageErrorCode.authRequired, yxTr('Google 授权已完成，但无法在本机保存授权记录'));
    }
    _providers.remove(id)?.close();
    _providers[id] = _googlePlayProvider(id, source,
        session: session, useProxy: existing?.useProxy ?? true);
    return id;
  }

  /// 这个账号是否已保存了桌面 OAuth JSON 的客户端信息（client_id / secret）：
  /// 有的话「重新授权」可直接拉起授权页，无需再选一次 JSON 文件；没有（如从旧版
  /// Google Play 授权或另一台设备迁移过来的账号）则需要先选一次 OAuth JSON。
  Future<bool> hasDesktopGoogleClient(String accountId) async {
    final credential = await _credentials.read(accountId);
    if (credential == null || credential.username == googlePlayUser) {
      return false;
    }
    try {
      final saved = jsonDecode(credential.password);
      return saved is Map<String, dynamic> &&
          saved['secret'] is String &&
          (saved['secret'] as String).isNotEmpty;
    } on FormatException {
      return false;
    }
  }

  Future<void> reconnectGoogle(
      StorageAccount account, Future<void> Function(Uri) openBrowser) async {
    final credential = await _credentials.read(account.id);
    // 占位凭证（另一台设备上授权的）在这里没有 client id 可用。
    if (credential == null || credential.username == googlePlayUser) {
      throw StorageException(
          StorageErrorCode.authRequired, yxTr('请用桌面 OAuth JSON 重新连接'));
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

  /// 是否拥有向用户可见 Google Drive 目录新建文件夹/上传歌曲的写权限。
  static bool _canWriteDrive(Map<String, dynamic> saved) =>
      (saved['scopes'] as List?)?.contains(googleDriveWriteScope) ?? false;

  GoogleDriveProvider _googleProvider(
      String id, GoogleClient client, String refresh,
      {GoogleSession? session,
      bool canWrite = true,
      bool canWriteDrive = true,
      required bool useProxy}) {
    // 换令牌和访问 Drive 走同一套代理决定。
    final auth = GoogleDesktopAuth(client,
        tokenEndpoint: _googleTokenEndpoint,
        findProxy: useProxy ? _proxy.findProxy : _direct);
    Future<GoogleSession>? pending;
    Future<GoogleSession> renew() async {
      final token = await auth.refresh(refresh);
      if (token.refreshToken != refresh) {
        await _saveGoogle(id, client, token.refreshToken, scopes: [
          if (canWriteDrive) googleDriveWriteScope,
          if (!canWriteDrive) googleDriveReadOnlyScope,
          if (canWrite) googleDriveScopes.last,
        ]);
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
    },
        client: _httpClientFor(useProxy: useProxy),
        endpoint: _driveEndpoint,
        canWrite: canWrite,
        canWriteDrive: canWriteDrive);
  }

  /// Android 的 GoogleDriveProvider：令牌由 Google Play 服务现取，本地只
  /// 缓存到过期前一分钟；过期或被 Drive 拒掉（forceRefresh）时带着旧令牌
  /// 再要一个，同一时刻只发一次请求。令牌由 Google Play 服务去要，不经过
  /// 这里的连接池；只有访问 Drive 的请求按 [useProxy] 走。
  GoogleDriveProvider _googlePlayProvider(String id, GoogleTokenSource source,
      {GoogleAccessToken? session, required bool useProxy}) {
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
    }, client: _httpClientFor(useProxy: useProxy), endpoint: _driveEndpoint);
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
      throw StorageException(
          StorageErrorCode.unsupported, yxTr('此构建未配置百度网盘应用'));
    }
    // 百度网盘是国内服务：新账号缺省不走代理，重新授权的按它自己的开关。
    final useProxy = reconnect?.useProxy ?? false;
    final auth = BaiduAuth(app,
        oauthEndpoint: _baiduOauthEndpoint,
        client: _httpClientFor(useProxy: useProxy)..autoUncompress = true);
    final code = await auth.requestDeviceCode();
    onCode(code);
    await openBrowser(code.verificationUri);
    var session = await auth.waitForApproval(code, cancelled: cancelled);
    final probe = BaiduProvider(
        (({required forceRefresh}) async => session.accessToken),
        appName: app.appName,
        endpoint: _baiduEndpoint,
        locateEndpoint: _baiduLocateEndpoint,
        client: _httpClientFor(useProxy: useProxy));
    final ({String uk, String name}) identity;
    try {
      identity = await probe.account();
    } finally {
      probe.close();
    }
    if (reconnect != null && reconnect.identity != identity.uk) {
      throw StorageException(
          StorageErrorCode.authRequired, yxTr('请用原来的百度网盘账号授权'));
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
      'config': {
        'appName': app.appName,
        'useProxy': existing?.useProxy ?? false,
      },
    });
    final id = result['id'] as String;
    try {
      await _saveBaidu(id, session);
    } catch (_) {
      if (existing == null) {
        await _core.call(CoreMethods.accountRemove, {'id': id});
      }
      throw StorageException(
          StorageErrorCode.authRequired, yxTr('百度网盘授权已完成，但无法将凭证保存到系统凭证库'));
    }
    _providers.remove(id)?.close();
    final provider = _baiduProvider(id, app,
        session: session, useProxy: existing?.useProxy ?? false);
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
      {BaiduSession? session, required bool useProxy}) {
    final auth = BaiduAuth(app,
        oauthEndpoint: _baiduOauthEndpoint,
        client: _httpClientFor(useProxy: useProxy)..autoUncompress = true);
    Future<BaiduSession>? pending;
    Future<BaiduSession> renew() async {
      final refresh = session?.refreshToken;
      if (refresh == null || refresh.isEmpty) {
        throw StorageException(
            StorageErrorCode.authRequired, yxTr('百度网盘需要重新授权'));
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
        locateEndpoint: _baiduLocateEndpoint,
        client: _httpClientFor(useProxy: useProxy));
  }

  Future<StorageProvider> providerFor(String id) async {
    if (_providers[id] case final provider?) return provider;
    final account = (await list()).where((a) => a.id == id).firstOrNull;
    final credential = account == null ? null : await _credentials.read(id);
    if (account == null || credential == null) {
      throw StorageException(StorageErrorCode.authRequired, yxTr('音乐源需要在本机授权'));
    }
    if (account.kind == 'gdrive') {
      final play = _googlePlay;
      // 占位凭证只配 Google Play 服务。换过设备的库（手机上授权的账号搬到
      // 电脑上）两边对不上，让用户重新授权，别拿桌面 OAuth 去解 '{}'。
      if (credential.username == googlePlayUser) {
        if (play == null) {
          throw StorageException(StorageErrorCode.authRequired,
              yxTr('这个 Google 账号是在另一台设备上授权的，请重新授权'));
        }
        return _providers.putIfAbsent(id,
            () => _googlePlayProvider(id, play, useProxy: account.useProxy));
      }
      final client = _googleClient(credential);
      final saved = jsonDecode(credential.password) as Map<String, dynamic>;
      return _providers.putIfAbsent(
          id,
          () => _googleProvider(id, client, saved['refresh'] as String,
              canWrite: _canWriteAppData(saved),
              canWriteDrive: _canWriteDrive(saved),
              useProxy: account.useProxy));
    }
    if (account.kind == 'baidu') {
      final app = _baiduApp;
      final session = _baiduSession(credential);
      if (app == null || session == null) {
        throw StorageException(
            StorageErrorCode.authRequired, yxTr('百度网盘需要重新授权'));
      }
      return _providers.putIfAbsent(
          id,
          () => _baiduProvider(id, app,
              session: session, useProxy: account.useProxy));
    }
    if (account.kind == 'synology') {
      final qcId = account.config['qcId'] as String? ?? '';
      if (qcId.isEmpty) {
        throw StorageException(
            StorageErrorCode.authRequired, yxTr('群晖 QuickConnect 配置已损坏，请重新连接'));
      }
      return _providers.putIfAbsent(
          id,
          () => SynologyProvider(
                qcId: qcId,
                username: credential.username,
                password: credential.password,
                client: _httpClientFor(
                    useProxy: account.useProxy, trustFirst: false),
                discoveryEndpoint: _synologyDiscoveryEndpoint,
                directBase: _synologyDirectBase,
              ));
    }
    if (account.kind == 'icloud') {
      return _providers.putIfAbsent(
          id, () => ICloudDriveProvider(bookmarkId: account.identity));
    }
    if (account.kind != 'webdav') {
      throw StorageException(StorageErrorCode.unsupported, yxTr('不支持该音乐源'));
    }
    return _providers.putIfAbsent(
        id,
        () => WebDavProvider(
              base: webDavBase(account.config['baseUrl'] as String),
              username: credential.username,
              password: credential.password,
              allowCleartext: account.config['allowCleartext'] == true,
              client: _httpClientFor(
                  useProxy: account.useProxy,
                  fingerprint:
                      account.config['certFingerprint'] as String? ?? ''),
            ));
  }

  /// 连接 iOS 本地安全作用域书签形式的 iCloud Drive 文件夹（方案 A2），
  /// 同时把该文件夹登记为音乐库根，无需用户再点一次「添加文件夹」。
  Future<({String accountId, String rootId, String name})> addICloudFolder({
    required String bookmarkId,
    required String displayName,
  }) async {
    final cleanId = bookmarkId.trim();
    if (cleanId.isEmpty) {
      throw StorageException(
          StorageErrorCode.protocol, yxTr('未能取得 iCloud 目录授权'));
    }
    final cleanName =
        displayName.trim().isEmpty ? 'iCloud Drive' : displayName.trim();
    final data = await _core.call(CoreMethods.accountUpsert, {
      'kind': 'icloud',
      'identity': cleanId,
      'displayName': cleanName,
      'useForSync': false,
      'config': const {'useProxy': false},
    });
    final accountId = data['id'] as String;
    final rootRes = await _core.call(CoreMethods.libraryAddRoot, {
      'kind': 'icloud',
      'accountId': accountId,
      'path': icloudRootUri(cleanId, ''),
      'locator': '',
      'displayName': cleanName,
      'syncEnabled': false,
    });
    return (
      accountId: accountId,
      rootId: rootRes['rootId'] as String,
      name: cleanName,
    );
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
    if (account.kind == 'synology') {
      final qcId = account.config['qcId'] as String? ?? '';
      var cleanPath = path.trim();
      while (cleanPath.startsWith('/')) {
        cleanPath = cleanPath.substring(1);
      }
      while (cleanPath.endsWith('/')) {
        cleanPath = cleanPath.substring(0, cleanPath.length - 1);
      }
      final result = await _core.call(CoreMethods.libraryAddRoot, {
        'kind': 'synology',
        'accountId': account.id,
        'path': synologyRootUri(qcId, cleanPath),
        'locator': cleanPath,
        'displayName':
            cleanPath.isEmpty ? account.displayName : cleanPath.split('/').last,
      });
      return result['rootId'] as String;
    }
    if (account.kind == 'icloud') {
      final result = await _core.call(CoreMethods.libraryAddRoot, {
        'kind': 'icloud',
        'accountId': account.id,
        'path': icloudRootUri(account.identity, path),
        'locator': path,
        'displayName':
            path.isEmpty ? account.displayName : path.split('/').last,
        'syncEnabled': false,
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

  /// 账号的「走代理」开关（design.md §19.2 #23，FR-7.7）。同样是整行覆盖，
  /// 所以带着原来的 config 只换这一项；换完把这个账号缓存的连接池丢掉，
  /// 下一次用按新设置建的。
  Future<void> setUseProxy(StorageAccount account, bool value) async {
    await _core.call(CoreMethods.accountUpsert, {
      'id': account.id,
      'kind': account.kind,
      'identity': account.identity,
      'displayName': account.displayName,
      'config': {...account.config, 'useProxy': value},
      'useForSync': account.useForSync,
    });
    _providers.remove(account.id)?.close();
  }

  Future<void> remove(String id) async {
    // Android：Google Play 服务那边的授权也撤掉，否则下次点「连接」会不声不响
    // 地回到同一个账号。尽力而为，失败不影响下面的本地删除。
    final account = (await list()).where((a) => a.id == id).firstOrNull;
    if (account != null && account.kind == 'gdrive') {
      await _googlePlay?.revoke(account.identity);
    } else if (account != null && account.kind == 'icloud') {
      await ICloudDriveProvider.removeBookmark(account.identity);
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
