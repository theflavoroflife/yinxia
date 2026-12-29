// design.md §19.6：Google 授权的三个平台实现。桌面上是 GoogleDesktopAuth：
// 系统浏览器、回环地址和 PKCE，拿 refresh token。iOS 走同一条路，只是授权页由
// 系统的授权窗口弹出来（SystemAuthorization，通道 yinxia/web_auth →
// WebAuthBridge.swift；design.md §20.4 落地注）。Android 上是 GooglePlayAuth：
// 访问令牌由 Google Play 服务的 AuthorizationClient 发（通道
// yinxia/google_auth → GoogleAuthBridge.kt），没有 refresh token，过期后再要。
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:file_selector/file_selector.dart';
import 'package:flutter/services.dart';
import 'package:yinxia/l10n/yx_l10n.dart';

import 'http_factory.dart';
import 'storage_provider.dart';

typedef GoogleClient = ({String id, String secret});
typedef GoogleSession = ({
  String accessToken,
  String refreshToken,
  DateTime expires
});

/// Google Play 服务签发的访问令牌：只有 accessToken，没有 refresh token，
/// 过期后再找系统要（design.md §19.6）。
typedef GoogleAccessToken = ({String accessToken, DateTime expires});

/// Android 上 Google 账号凭证的用户名占位。AccountRepository 靠它区分
/// 「这台设备上已授权」和桌面那种存 client id / refresh token 的凭证。
const googlePlayUser = 'google-play';

/// 完整 Google Drive 读写权限：支持读取音乐目录以及向用户指定/新建目录上传歌曲。
const googleDriveWriteScope = 'https://www.googleapis.com/auth/drive';

/// 旧版只读权限（仅用于向后兼容旧账号凭证校验）。
const googleDriveReadOnlyScope =
    'https://www.googleapis.com/auth/drive.readonly';

/// 桌面与 iOS 授权申请的 scope：读写用户挑的音乐文件夹 + 应用专用隐藏目录里读写
/// （投递箱同步与省流副本，design.md §19.14 落地注）。refresh token 只带授权当时
/// 点头同意的那几项，所以 AccountRepository 把它存进凭证，升级前连的账号在需要写
/// 音乐目录或应用数据目录时会提示重新授权一次。
const googleDriveScopes = [
  googleDriveWriteScope,
  'https://www.googleapis.com/auth/drive.appdata',
];

/// 一次授权里，授权页那一侧要知道、能做的事（两种做法见 [GoogleAuthorizationPrompt]）。
class GoogleAuthorizationRequest {
  GoogleAuthorizationRequest({
    required this.authorization,
    required this.redirect,
    required this.intercepted,
  });

  /// Google 的授权页（带 PKCE 和 state）。
  final Uri authorization;

  /// Google 授权完跳回来的地址（回环端口上的 /callback）。
  final Uri redirect;

  /// 授权窗口截下了跳向 [redirect] 的地址时，把那个地址交到这里（验 state、取
  /// 授权码都在这边）。浏览器真的访问了 [redirect] 时不用调，回环端口自己收到了。
  final void Function(Uri) intercepted;

  final _finished = <void Function()>[];
  final _ended = <void Function()>[];

  /// 回调到手之后要叫一遍的事：iOS 的授权窗口借此把自己关掉。桌面没有要收场的东西。
  void whenFinished(void Function() listener) => _finished.add(listener);

  /// 这一轮授权收场时叫一遍的事（成了、超时、换令牌失败都算）。回调到手的那条路上
  /// 窗口已经由 [whenFinished] 关了，这里是给「没等到回调就收场」补的：不关的话窗口
  /// 一直开着，用户下一次点「连接」原生会回「授权窗口已经开着」。
  void whenEnded(void Function() listener) => _ended.add(listener);

  /// 回环端口收到回调时由 GoogleDesktopAuth 叫。
  void notifyFinished() {
    for (final listener in _finished) {
      listener();
    }
  }

  /// 这一轮授权收场时由 GoogleDesktopAuth 叫。
  void notifyEnded() {
    for (final listener in _ended) {
      listener();
    }
  }
}

/// 授权页怎么给用户看（桌面和 iOS 共用 GoogleDesktopAuth 的那套流程）。桌面把
/// request.authorization 交给系统浏览器，浏览器真的会去访问 request.redirect；iOS 用
/// 系统的授权窗口打开同一个地址（SystemAuthorization）。按 Apple 的文档，回调 scheme
/// 给 http 时授权窗口只认「和初始地址同 scheme 同主机」的跳转，Google 跳回 127.0.0.1
/// 的那一下多半不算（design.md §20.6 #16）——所以**按窗口截不住来设计**：跳转真的落到
/// 回环端口上，端口收到回调后调 whenFinished 让窗口收场；万一窗口截住了，把地址交给
/// request.intercepted，也走得通。两条路收到回调之后都走同一个校验。没等到回调就收场的
/// （超时、换令牌失败）由 GoogleDesktopAuth 调 whenEnded，窗口同样关掉。
typedef GoogleAuthorizationPrompt = Future<void> Function(
    GoogleAuthorizationRequest request);

/// 取 Google 访问令牌的来源。Android 由 GooglePlayAuth 实现；桌面那条路
/// （refresh token 换访问令牌）留在 AccountRepository._googleProvider 里。
abstract class GoogleTokenSource {
  /// [forceRefresh] 为真表示 Drive 刚拒绝了手里的令牌（401），必须换一个；
  /// [staleToken] 是手里那个（过期的或刚被拒的），实现可以拿它清掉本机缓存。
  Future<GoogleAccessToken> token(
      {required bool forceRefresh, String? staleToken});

  /// 撤销本 App 对这个 Google 账号的授权。尽力而为：账号已不在设备上、
  /// 没有 Google Play 服务都应当静默返回。
  Future<void> revoke(String? account) async {}

  /// 这台设备能不能走这条路（Android：有没有 Google Play 服务）。不能的话
  /// 页面不显示 Google Drive 入口（design.md §19.6 的缺省策略）。
  Future<bool> available() async => true;
}

/// 选 Google OAuth JSON 时交给文件选择器的类型组：
///  · Windows 用 extensions；
///  · iOS 只认 uniformTypeIdentifiers（`file_selector_ios` 只有 extensions 会抛 ArgumentError）；
///  · Android（尤其是 Android 9 及以下旧系统）的 MimeTypeMap 缺少 `json` 映射，必须同时给出
///    mimeTypes，否则文件选择器会把 `.json` 过滤掉。
XTypeGroup get googleOAuthJsonType => XTypeGroup(
      label: yxTr('Google 桌面 OAuth JSON'),
      extensions: const ['json'],
      mimeTypes: const [
        'application/json',
        'text/plain',
        'application/octet-stream',
      ],
      uniformTypeIdentifiers: const ['public.json'],
    );

GoogleClient googleDesktopClient(String json) {
  final document = jsonDecode(json);
  final installed = document is Map ? document['installed'] : null;
  final id = installed is Map ? installed['client_id'] : null;
  final secret = installed is Map ? installed['client_secret'] : null;
  if (id is! String ||
      !id.endsWith('.apps.googleusercontent.com') ||
      secret is! String ||
      secret.isEmpty) {
    throw FormatException(yxTr('请选择 Google Cloud 的桌面应用 OAuth JSON'));
  }
  return (id: id, secret: secret);
}

class GoogleDesktopAuth {
  /// [findProxy] 决定换令牌的请求走不走代理（design.md §19.2 #23，FR-7.7），
  /// 由 AccountRepository 按「网络代理」设置给；不传 = 直连。浏览器里打开的
  /// 授权页走的是浏览器自己的代理设置，和这里无关。
  GoogleDesktopAuth(this.client,
      {Uri? tokenEndpoint, String Function(Uri)? findProxy})
      : _tokenEndpoint =
            tokenEndpoint ?? Uri.https('oauth2.googleapis.com', '/token'),
        _findProxy = findProxy ?? _direct;
  final GoogleClient client;
  final Uri _tokenEndpoint;
  final String Function(Uri) _findProxy;

  static String _direct(Uri _) => 'DIRECT';

  static String _base64(List<int> data) =>
      base64Url.encode(data).replaceAll('=', '');

  static String _random() {
    final random = Random.secure();
    return _base64(List.generate(32, (_) => random.nextInt(256)));
  }

  /// 桌面：[openBrowser] 把授权页交给系统浏览器，Google 跳回本机的回环端口。
  Future<GoogleSession> authorize(Future<void> Function(Uri) openBrowser,
          {String? loginHint}) =>
      authorizeWith((request) => openBrowser(request.authorization),
          loginHint: loginHint);

  /// 桌面和 iOS 共用的那一段：开回环端口、拼授权页（PKCE）、等授权码、换令牌。
  /// [prompt] 负责把授权页给用户看（两种做法见 GoogleAuthorizationPrompt）。回环端口
  /// 两个平台都开着、回调从哪里来都行：桌面上浏览器访问它；iOS 上多半也是授权窗口里
  /// 的网页访问它（窗口截不住跳转，见 GoogleAuthorizationPrompt），收到之后叫
  /// whenFinished 让窗口收场。
  Future<GoogleSession> authorizeWith(GoogleAuthorizationPrompt prompt,
      {String? loginHint}) async {
    final HttpServer server;
    try {
      server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    } on SocketException {
      throw StorageException(
          StorageErrorCode.offline, yxTr('无法打开本机 Google 授权回调端口'));
    }
    final redirect = Uri.parse('http://127.0.0.1:${server.port}/callback');
    final verifier = _random();
    final state = _random();
    final result = Completer<String>();
    late final GoogleAuthorizationRequest request;
    // 回调地址对不对（路径和 state）；对的就把授权码收下。浏览器访问回环端口和
    // 授权窗口截下跳转两条路都走这里。不对的不回话，等下一个。
    void take(Uri uri) {
      if (uri.path != '/callback' ||
          uri.queryParameters['state'] != state ||
          result.isCompleted) {
        return;
      }
      final code = uri.queryParameters['code'];
      if (code == null || code.isEmpty) {
        result.completeError(StorageException(
            StorageErrorCode.authRequired, yxTr('Google 授权未完成')));
      } else {
        result.complete(code);
      }
    }

    request = GoogleAuthorizationRequest(
      authorization: Uri.https('accounts.google.com', '/o/oauth2/v2/auth', {
        'client_id': client.id,
        'redirect_uri': '$redirect',
        'response_type': 'code',
        'scope': googleDriveScopes.join(' '),
        'access_type': 'offline',
        'prompt': 'consent',
        'state': state,
        'code_challenge': _base64(sha256.convert(ascii.encode(verifier)).bytes),
        'code_challenge_method': 'S256',
        if (loginHint != null) 'login_hint': loginHint,
      }),
      redirect: redirect,
      intercepted: take,
    );

    final requests = server.listen((http) async {
      final uri = http.uri;
      final valid = http.method == 'GET' &&
          uri.path == '/callback' &&
          uri.queryParameters['state'] == state;
      http.response.statusCode = valid ? 200 : 400;
      http.response.headers.set('Cache-Control', 'no-store');
      http.response.headers.contentType = ContentType.text;
      http.response.write(valid && uri.queryParameters['code'] != null
          ? 'Return to Yinxia to finish connecting.'
          : 'Google Drive authorization was not completed.');
      await http.response.close();
      if (valid) {
        take(uri);
        request.notifyFinished();
      }
    });
    // 授权页那一侧：没打开 / 被取消时回调还没到手，这才是失败。到手之后它怎么收场
    // 都不管——iOS 上授权窗口没截住跳转、回环端口先收到的话，窗口是靠 whenFinished
    // 登记的办法关掉的，系统随后报的是「取消」。
    unawaited(
        Future<void>.sync(() => prompt(request)).catchError((Object error) {
      if (!result.isCompleted) result.completeError(error);
    }));
    try {
      final code = await result.future.timeout(const Duration(minutes: 3),
          onTimeout: () {
        throw StorageException(
            StorageErrorCode.authRequired, yxTr('Google 登录已超时'));
      });
      return await _exchange({
        'grant_type': 'authorization_code',
        'code': code,
        'redirect_uri': '$redirect',
        'code_verifier': verifier,
      });
    } finally {
      await requests.cancel();
      await server.close(force: true);
      // 回环端口关了，之后再来的回调没人收：授权窗口（如果有）也该关了。
      request.notifyEnded();
    }
  }

  Future<GoogleSession> refresh(String refreshToken) => _exchange({
        'grant_type': 'refresh_token',
        'refresh_token': refreshToken,
      });

  Future<GoogleSession> _exchange(Map<String, String> fields) async {
    // 令牌接口返回 JSON，可以解压。音频区间读取需要保留原字节，仍由存储层控制。
    final http = storageHttpClient(findProxy: _findProxy)
      ..autoUncompress = true;
    const timeout = Duration(seconds: 20);
    try {
      final request = await http.postUrl(_tokenEndpoint).timeout(timeout);
      request.followRedirects = false;
      request.headers.contentType =
          ContentType('application', 'x-www-form-urlencoded');
      final form = utf8.encode(Uri(queryParameters: {
        ...fields,
        'client_id': client.id,
        'client_secret': client.secret,
      }).query);
      request.contentLength = form.length;
      request.add(form);
      final response = await request.close().timeout(timeout);
      final body =
          await response.transform(utf8.decoder).join().timeout(timeout);
      if (response.statusCode != 200) {
        // 只显示已知错误名，响应正文可能包含账号信息。
        String? reason;
        try {
          final error = jsonDecode(body);
          final code = error is Map ? error['error'] : null;
          if (const {
            'invalid_grant',
            'invalid_client',
            'unauthorized_client',
            'invalid_request',
            'access_denied'
          }.contains(code)) {
            reason = code as String;
          }
        } on FormatException {
          // 代理可能返回 HTML，保留 HTTP 状态码。
        }
        throw StorageException(
            response.statusCode < 500
                ? StorageErrorCode.authRequired
                : StorageErrorCode.offline,
            reason == null
                ? yxTr('Google 令牌请求失败（HTTP {status}）',
                    {'status': response.statusCode})
                : yxTr('Google 令牌请求失败（HTTP {status}，{reason}）',
                    {'status': response.statusCode, 'reason': reason}));
      }
      final json = jsonDecode(body) as Map<String, dynamic>;
      final accessToken = json['access_token'] as String?;
      final refreshToken =
          json['refresh_token'] as String? ?? fields['refresh_token'];
      final expires = json['expires_in'] as int?;
      if (accessToken == null ||
          accessToken.isEmpty ||
          refreshToken == null ||
          refreshToken.isEmpty ||
          expires == null ||
          expires <= 0) {
        throw StorageException(
            StorageErrorCode.protocol, yxTr('Google 返回的令牌不完整'));
      }
      // Google 细粒度权限页允许用户取消勾选单条权限；若既无完整 drive 又无
      // drive.readonly，后续列目录会静默返回空列表而非 403，这里在授权完成时立刻拦截。
      final grantedScope = json['scope'];
      if (fields['grant_type'] == 'authorization_code' &&
          grantedScope is String &&
          grantedScope.trim().isNotEmpty) {
        final granted = grantedScope.split(RegExp(r'\s+')).toSet();
        final hasDriveAccess = granted.contains(googleDriveWriteScope) ||
            granted.contains(googleDriveReadOnlyScope);
        if (!hasDriveAccess) {
          throw StorageException(
            StorageErrorCode.authRequired,
            yxTr('请在 Google 授权页勾选「查看和下载您的所有 Google 云端硬盘文件」权限后重试'),
          );
        }
      }
      return (
        accessToken: accessToken,
        refreshToken: refreshToken,
        expires: DateTime.now().add(Duration(seconds: expires))
      );
    } on SocketException {
      throw StorageException(
          StorageErrorCode.offline, yxTr('无法连接 Google 授权服务'));
    } on HandshakeException {
      throw StorageException(
          StorageErrorCode.offline, yxTr('无法验证 Google 授权服务的 HTTPS 连接'));
    } on HttpException {
      throw StorageException(
          StorageErrorCode.protocol, yxTr('Google 授权服务的 HTTP 连接中断'));
    } on FormatException {
      throw StorageException(
          StorageErrorCode.protocol, yxTr('Google 授权服务返回了无法读取的响应'));
    } on TimeoutException {
      throw StorageException(
          StorageErrorCode.offline, yxTr('连接 Google 授权服务超时'));
    } finally {
      http.close(force: true);
    }
  }
}

/// Android：访问令牌由 Google Play 服务的 AuthorizationClient 签发
/// （design.md §19.6）。通道 yinxia/google_auth → GoogleAuthBridge.kt。
/// 代码里不带 client ID：Google Cloud 上登记的是「包名 com.yinxia.app +
/// 签名 SHA-1」，对不上原生侧报 developer。
class GooglePlayAuth implements GoogleTokenSource {
  GooglePlayAuth({MethodChannel? channel})
      : _channel = channel ?? const MethodChannel('yinxia/google_auth');

  final MethodChannel _channel;

  /// Google 的访问令牌约一小时有效；AuthorizationResult 不带有效期，按
  /// 五十分钟算，宁可提前换新的。
  static const tokenLifetime = Duration(minutes: 50);

  @override
  Future<GoogleAccessToken> token(
      {required bool forceRefresh, String? staleToken}) async {
    final Map<dynamic, dynamic>? result;
    try {
      result = await _channel.invokeMethod<Map<dynamic, dynamic>>('authorize', {
        // 过期或被拒掉的旧令牌先让原生侧从 Google Play 服务的缓存里清掉，
        // 否则 authorize() 可能把同一个令牌原样发回来。
        if (staleToken != null) 'clearToken': staleToken,
      });
    } on PlatformException catch (e) {
      throw StorageException(
          switch (e.code) {
            'network' => StorageErrorCode.offline,
            'unavailable' => StorageErrorCode.unsupported,
            _ => StorageErrorCode.authRequired,
          },
          switch (e.code) {
            'cancelled' => yxTr('已取消 Google 授权'),
            'network' => yxTr('无法连接 Google Play 服务，请检查网络后重试'),
            'update' => yxTr('Google Play 服务版本太旧，请先更新再连接 Google Drive'),
            'unavailable' => yxTr('这台设备没有 Google Play 服务，无法连接 Google Drive'),
            'developer' =>
              yxTr('此安装包的包名或签名没有在 Google Cloud 注册，无法连接 Google Drive'),
            _ => e.message == null
                ? yxTr('Google 授权失败')
                : yxTr('Google 授权失败（{message}）', {'message': e.message}),
          });
    } on MissingPluginException {
      throw StorageException(
          StorageErrorCode.authRequired, yxTr('Google Play 服务接口不可用'));
    }
    final accessToken = result?['accessToken'] as String?;
    if (accessToken == null || accessToken.isEmpty) {
      throw StorageException(
          StorageErrorCode.protocol, yxTr('Google Play 服务没有返回访问令牌'));
    }
    return (
      accessToken: accessToken,
      expires: DateTime.now().add(tokenLifetime)
    );
  }

  @override
  Future<void> revoke(String? account) async {
    try {
      await _channel.invokeMethod<void>('revoke', {'account': account});
    } on PlatformException {
      // 撤销是尽力而为：账号已经从设备上删掉时会走到这里，本地记录照删。
    } on MissingPluginException {
      // 同上。
    }
  }

  @override
  Future<bool> available() async {
    try {
      return await _channel.invokeMethod<bool>('available') ?? false;
    } on PlatformException {
      return false;
    } on MissingPluginException {
      return false;
    }
  }
}

/// iOS 的系统授权窗口（design.md §20.4 落地注；通道 yinxia/web_auth →
/// WebAuthBridge.swift 的 ASWebAuthenticationSession）。它只做一件事：把 Google 的
/// 授权页弹出来。授权窗口里的网页跳回回环地址时，回调多半是由 GoogleDesktopAuth 那边
/// 的回环端口收到的（窗口截不住这一跳，见 GoogleAuthorizationPrompt）：它调
/// whenFinished，这里就把窗口关掉（dismiss），省得用户看着「Return to Yinxia」那一页
/// 自己点取消。万一窗口把这一跳截下来了，地址交给 request.intercepted，同样走得通。
/// 验 state、换令牌都还在 GoogleDesktopAuth 里——所以和桌面用同一个 OAuth 客户端
/// （「桌面应用」那份 JSON），同样拿 refresh token，不用另外在 Google Cloud 注册
/// iOS 客户端。
class SystemAuthorization {
  SystemAuthorization({MethodChannel? channel})
      : _channel = channel ?? const MethodChannel('yinxia/web_auth');

  final MethodChannel _channel;

  Future<void> present(GoogleAuthorizationRequest request) async {
    request.whenFinished(() => unawaited(_dismiss()));
    request.whenEnded(() => unawaited(_dismiss()));
    final String? callback;
    try {
      callback = await _channel.invokeMethod<String>('present', {
        'url': '${request.authorization}',
        'scheme': request.redirect.scheme,
      });
    } on PlatformException catch (e) {
      throw StorageException(
          switch (e.code) {
            'unavailable' => StorageErrorCode.unsupported,
            _ => StorageErrorCode.authRequired,
          },
          switch (e.code) {
            'cancelled' => yxTr('已取消 Google 授权'),
            'unavailable' => yxTr('无法弹出 Google 授权窗口'),
            'busy' => yxTr('Google 授权窗口已经开着'),
            _ => e.message == null
                ? yxTr('Google 授权失败')
                : yxTr('Google 授权失败（{message}）', {'message': e.message}),
          });
    } on MissingPluginException {
      throw StorageException(
          StorageErrorCode.authRequired, yxTr('系统授权窗口接口不可用'));
    }
    final uri = callback == null ? null : Uri.tryParse(callback);
    if (uri == null) {
      // 窗口关掉了却没说为什么：当用户没完成授权。
      throw StorageException(
          StorageErrorCode.authRequired, yxTr('Google 授权未完成'));
    }
    request.intercepted(uri);
  }

  /// 回调已经从回环端口收到了、或者这一轮授权没等到回调就收场了：授权窗口可以关了。
  /// 没有窗口开着时原生侧什么都不做。
  Future<void> _dismiss() async {
    try {
      await _channel.invokeMethod<void>('dismiss');
    } on PlatformException {
      // 关不掉就算了：用户自己点取消，Dart 那边不当成失败。
    } on MissingPluginException {
      // 同上。
    }
  }
}
