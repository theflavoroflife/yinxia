// design.md §19.2 #23（FR-7.7 应用内代理）：用不用代理、用哪一个的纯逻辑。
//
// 分两层：
//   · 全局的「网络代理」三选一（跟随系统 / 手动填写 / 不使用），存 config.json 的
//     network.proxy（AppConfig.proxySettings）；
//   · 每个账号一个「走代理」开关（accounts 表 config 里的 useProxy）：Google Drive
//     缺省走，WebDAV / 百度网盘缺省不走。
// 两层都为真才经过代理。每次要建连接时现算（ProxyRules.findProxy），所以改了设置
// 不用重启，之后新建的连接立刻按新设置走。
//
// 只支持 HTTP 代理（https 请求也走它，靠 CONNECT 隧道，TLS 仍然是端到端的）：
// Dart 的 HttpClient 认识的代理指令只有 `PROXY [用户名:密码@]主机:端口` 和
// `DIRECT`，没有 SOCKS。系统代理的原文由 platform/system_proxy.dart 从 Windows
// 注册表里读出来交到这里。
//
// 判定的逻辑不碰 IO，任何平台的用例都能跑；用到 dart:io 的只有一处——
// `ProxyRules.findProxy` 退回环境变量的那一步。`ProxyMode` / `ProxySettings`
// 在 proxy_settings.dart（纯文件，design.md §23.4），这里转出去。
import 'dart:io';

import 'package:yinxia/l10n/yx_l10n.dart';

import '../../platform/yx_platform.dart';
import 'proxy_settings.dart';

export 'proxy_settings.dart';

/// 一个 HTTP 代理：主机、端口，可选的用户名密码。
class ProxyAddress {
  const ProxyAddress({
    required this.host,
    required this.port,
    this.username = '',
    this.password = '',
  });

  /// 主机名或 IP（IPv6 不带方括号）。
  final String host;
  final int port;
  final String username;
  final String password;

  bool get hasCredentials => username.isNotEmpty;

  String get _authority => host.contains(':') ? '[$host]' : host;

  /// `HttpClient.findProxy` 认得的写法。
  String get directive => hasCredentials
      ? 'PROXY $username:$password@$_authority:$port'
      : 'PROXY $_authority:$port';

  /// 给人看的（不带密码）。
  String get display =>
      '${hasCredentials ? '$username@' : ''}$_authority:$port';
}

/// 解析用户填的代理地址：`127.0.0.1:7890`、`http://127.0.0.1:7890`、
/// `http://用户名:密码@主机:端口`、`[::1]:7890`。端口必须写。地址不对时抛
/// [FormatException]，说明文字直接给用户看。
///
/// 用户名和密码按 URL 的规矩写，交给代理之前解码：特殊字符写成 `% 编码`
/// （密码里的 `@` 写成 `%40`，`%` 本身写成 `%25`），中文可以直接写。用户名里不能有
/// `:` 和 `@`（Dart 的 HttpClient 靠这两个字符拆指令）；密码里可以有，但用户名和
/// 密码里都不能有空格，密码里不能有分号。
ProxyAddress parseProxyAddress(String text) {
  var value = text.trim();
  if (value.isEmpty) {
    throw FormatException(yxTr('请填写代理地址，例如 127.0.0.1:7890'));
  }
  final schemeEnd = value.indexOf('://');
  if (schemeEnd > 0) {
    final scheme = value.substring(0, schemeEnd).toLowerCase();
    if (scheme != 'http') {
      throw FormatException(
        scheme.startsWith('socks')
            ? yxTr('音匣只支持 HTTP 代理，不支持 SOCKS。代理软件一般同时提供 HTTP 代理端口，请填那一个')
            : yxTr('代理地址的开头只能是 http://，也可以不写（例如 127.0.0.1:7890）'),
      );
    }
    value = value.substring(schemeEnd + 3);
  } else if (value.startsWith('//')) {
    throw FormatException(
        yxTr('代理地址请写成 127.0.0.1:7890 或 http://127.0.0.1:7890'));
  }
  if (value.endsWith('/')) value = value.substring(0, value.length - 1);
  if (value.contains(RegExp(r'[/?#\s]'))) {
    throw FormatException(yxTr('代理地址只写「主机:端口」，不要带路径'));
  }
  // `@` 只能有一个：前面是用户名和密码，后面是主机。多出来的一般是密码里带了 `@`。
  if ('@'.allMatches(value).length > 1) {
    throw FormatException(
        yxTr('代理地址里只能有一个 @（用户名和密码之后那个）：密码里的 @ 请写成 %40，用户名里不能有 @'));
  }
  final uri = Uri.tryParse('http://$value');
  if (uri == null || uri.host.isEmpty) {
    throw FormatException(yxTr('看不懂这个地址：请写成「主机:端口」，例如 127.0.0.1:7890'));
  }
  if (!uri.hasPort) {
    throw FormatException(yxTr('代理地址缺少端口，例如 127.0.0.1:7890'));
  }
  if (uri.port < 1 || uri.port > 65535) {
    throw FormatException(yxTr('代理端口要在 1 到 65535 之间'));
  }
  final userInfo = uri.userInfo;
  if (userInfo.isEmpty) return ProxyAddress(host: uri.host, port: uri.port);
  // 用户名到第一个「:」为止，后面全是密码。
  final separator = userInfo.indexOf(':');
  final username = _decodeCredential(
      separator < 0 ? userInfo : userInfo.substring(0, separator));
  final password =
      separator < 0 ? '' : _decodeCredential(userInfo.substring(separator + 1));
  if (username.isEmpty || password.isEmpty) {
    throw FormatException(yxTr('代理的用户名和密码要一起填'));
  }
  if (username.contains(':') ||
      username.contains('@') ||
      RegExp(r'\s').hasMatch('$username$password')) {
    throw FormatException(yxTr('代理的用户名里不能有 : 或 @，用户名和密码里不能有空格'));
  }
  // HttpClient 用分号分隔多条代理指令，密码里的分号会把这一条拆坏。
  if (password.contains(';')) {
    throw FormatException(yxTr('代理的密码里不能有分号（;）'));
  }
  return ProxyAddress(
      host: uri.host, port: uri.port, username: username, password: password);
}

/// 地址里的用户名 / 密码是 URL 编码的（`Uri` 原样保存：`%40`、中文是 `%E7…`），
/// 交给代理之前解码。解不出 UTF-8 的（`%FF` 这种）按填错处理。
String _decodeCredential(String encoded) {
  try {
    return Uri.decodeComponent(encoded);
  } on FormatException {
    throw FormatException(
        yxTr('代理的用户名或密码里的 % 编码不对：特殊字符写成「% 加两位十六进制数」，% 本身写成 %25'));
  }
}

/// 本机回环地址（127.0.0.0/8、::1、localhost）：一律直连。代理软件多半连不到
/// 这台机器自己的回环地址，回环上跑的 NAS 端口转发、用例里的假服务也不该被代理。
bool isLoopbackHost(String host) {
  final name = host.toLowerCase();
  if (name == 'localhost' || name.endsWith('.localhost') || name == '::1') {
    return true;
  }
  final parts = name.split('.');
  return parts.length == 4 &&
      parts[0] == '127' &&
      parts.every((part) => int.tryParse(part) != null);
}

/// 例外名单里的一条。
typedef _BypassRule = ({
  String? scheme,
  int? port,
  bool local,
  bool Function(String host) matches,
});

/// 系统代理设置（design.md §19.2 #23）。Windows 上是注册表
/// `HKCU\Software\Microsoft\Windows\CurrentVersion\Internet Settings` 里的三个值，
/// [server] / [bypass] 存的是原文，按需解析：
///
///   ProxyServer    `127.0.0.1:7897` 或 `http=a:80;https=b:443`（分号分开，不带协议
///                  名的那一条对所有协议生效；每一条也可以写成 `https=a:443`）
///   ProxyOverride  例外名单：`localhost;127.*;10.*;…;<local>`（分号分开，支持 * 和 ?，
///                  `<local>` 指不含点的主机名，每条可以带 `:端口` 和 `协议://` 前缀）
///   AutoConfigURL  自动配置脚本（PAC）的地址。Dart 的 HttpClient 不会执行 PAC。
class SystemProxy {
  const SystemProxy({
    required this.server,
    this.bypass = '',
    this.autoConfigUrl = '',
  });

  /// 系统代理没开（或者这个平台没有可读的系统代理）。
  static const disabled = SystemProxy(server: '');

  final String server;
  final String bypass;
  final String autoConfigUrl;

  bool get enabled => server.trim().isNotEmpty;
  bool get hasAutoConfig => autoConfigUrl.trim().isNotEmpty;

  /// 协议名 → `主机:端口`；不带协议名的那一条记在空键下。按需求出来
  ///（这个类要保持 const 构造，没法缓存；一次判定里最多解析两三遍，都是几个
  /// 字符的拆分）。
  Map<String, String> get _entries => _parseEntries(server);

  static Map<String, String> _parseEntries(String server) {
    final entries = <String, String>{};
    for (var entry in server.split(';')) {
      entry = entry.trim();
      if (entry.isEmpty) continue;
      final equals = entry.indexOf('=');
      if (equals > 0 && !entry.substring(0, equals).contains(':')) {
        entries[entry.substring(0, equals).toLowerCase()] =
            entry.substring(equals + 1).trim();
      } else {
        entries[''] = entry;
      }
    }
    return entries;
  }

  /// [scheme] 这个协议在 ProxyServer 里的那一条（`主机:端口`）；没配 → null。
  String? entryFor(String scheme) =>
      _entries[scheme.toLowerCase()] ?? _entries[''];

  /// 只配了 SOCKS 代理（Dart 的 HttpClient 用不了）。
  bool get socksOnly =>
      _entries.isNotEmpty && _entries.keys.every((name) => name == 'socks');

  static ProxyAddress? _address(String entry) {
    // 每一条可以再带一个 `协议://` 前缀；没写端口按 80（系统代理的缺省）。
    final start = entry.indexOf('://');
    var authority = (start < 0 ? entry : entry.substring(start + 3)).trim();
    // 中间还有空白的是写坏了的值。不挡的话 Uri 会把空格编码成 %20 当成主机名。
    if (authority.isEmpty || RegExp(r'\s').hasMatch(authority)) return null;
    if (!authority.contains(':')) authority = '$authority:80';
    final uri = Uri.tryParse('http://$authority');
    if (uri == null || uri.host.isEmpty || uri.port < 1 || uri.port > 65535) {
      return null;
    }
    return ProxyAddress(host: uri.host, port: uri.port);
  }

  /// [url] 这个协议该走的代理；系统代理没开、或者没给这个协议配 → null（直连）。
  ProxyAddress? proxyFor(Uri url) {
    final entry = entryFor(url.scheme);
    return entry == null ? null : _address(entry);
  }

  List<_BypassRule> get _bypass => [
        for (var entry in bypass.split(RegExp(r'[;,]')))
          if (entry.trim().isNotEmpty) _rule(entry.trim()),
      ];

  static _BypassRule _rule(String entry) {
    String? scheme;
    final schemeEnd = entry.indexOf('://');
    if (schemeEnd > 0) {
      scheme = entry.substring(0, schemeEnd).toLowerCase();
      entry = entry.substring(schemeEnd + 3);
    }
    int? port;
    // 可选的端口：`主机:443`（IPv6 字面量外面有方括号，不按端口切）。
    if (!entry.startsWith('[')) {
      final colon = entry.lastIndexOf(':');
      if (colon >= 0 && int.tryParse(entry.substring(colon + 1)) != null) {
        port = int.parse(entry.substring(colon + 1));
        entry = entry.substring(0, colon);
      }
    }
    return (
      scheme: scheme,
      port: port,
      local: entry.toLowerCase() == '<local>',
      matches: _wildcard(entry),
    );
  }

  /// `*` 任意多个字符、`?` 任意一个字符；不分大小写。
  static bool Function(String) _wildcard(String pattern) {
    final buffer = StringBuffer('^');
    for (final rune in pattern.toLowerCase().runes) {
      final char = String.fromCharCode(rune);
      buffer.write(switch (char) {
        '*' => '.*',
        '?' => '.',
        _ => RegExp.escape(char),
      });
    }
    final regex = RegExp('${buffer.toString()}\$');
    return (host) => regex.hasMatch(host);
  }

  /// [url] 在例外名单里（系统代理开着时，这些地址直连）。
  bool shouldBypass(Uri url) {
    final host = url.host.toLowerCase();
    final scheme = url.scheme.toLowerCase();
    for (final rule in _bypass) {
      if (rule.scheme != null && rule.scheme != scheme) continue;
      if (rule.port != null && rule.port != url.port) continue;
      if (rule.local ? !host.contains('.') : rule.matches(host)) return true;
    }
    return false;
  }

  /// 系统代理设了、但音匣用不了的情形，一句话说明；能用或者没设 → null。
  /// PAC 只在系统代理没开时算问题（开着的话按开着的那个走）。
  String? get problem {
    if (!enabled) {
      return hasAutoConfig ? yxTr('系统用的是「自动配置脚本」（PAC），音匣不支持') : null;
    }
    if (socksOnly) return yxTr('系统代理只配了 SOCKS，音匣只支持 HTTP 代理');
    return null;
  }
}

/// 一次判定的结果：[address] 是这次要走的代理（null = 直连）；直连而且值得向用户
/// 解释时，[reason] 说为什么（「系统代理没有打开」之类）。[fallThrough] 为真表示
/// 「系统代理没开，还可以去看看环境变量」——只有 system 模式会用到。
class ProxyDecision {
  const ProxyDecision({this.address, this.reason, this.fallThrough = false});

  final ProxyAddress? address;
  final String? reason;
  final bool fallThrough;

  bool get direct => address == null;

  String get directive => address?.directive ?? 'DIRECT';
}

/// 设置页「网络代理」卡片里的状态行（FR-7.7）：拿一个 Google 的地址按现在的
/// 设置判一次（AccountRepository.proxyStatus），把结果说成人话。
String proxyStatusLine(ProxyDecision decision) {
  final address = decision.address;
  if (address != null) {
    return yxTr('Google Drive 的连接将经过代理 {proxy}。', {'proxy': address.display});
  }
  final reason = decision.reason ?? yxTr('代理没有生效');
  return decision.fallThrough
      ? yxTr(
          'Google Drive 目前直连（{reason}；设置了 http_proxy / https_proxy 环境变量时按它走）。',
          {'reason': reason})
      : yxTr('Google Drive 目前直连：{reason}。', {'reason': reason});
}

/// 把「全局设置 + 系统代理」套到一个地址上。[settings] 每次现读，配置改了立刻生效。
class ProxyRules {
  const ProxyRules({
    required ProxySettings Function() settings,
    required SystemProxy Function() system,
  })  : _settings = settings,
        _system = system;

  final ProxySettings Function() _settings;
  final SystemProxy Function() _system;

  ProxyDecision decide(Uri url) {
    if (isLoopbackHost(url.host)) {
      return ProxyDecision(reason: yxTr('本机地址一律直连'));
    }
    final settings = _settings();
    switch (settings.mode) {
      case ProxyMode.none:
        return ProxyDecision(reason: yxTr('网络代理设成了「不使用代理」'));
      case ProxyMode.manual:
        if (settings.url.trim().isEmpty) {
          return ProxyDecision(reason: yxTr('还没有填写代理地址'));
        }
        try {
          return ProxyDecision(address: parseProxyAddress(settings.url));
        } on FormatException catch (e) {
          return ProxyDecision(
              reason: yxTr('代理地址没法使用（{error}）', {'error': e.message}));
        }
      case ProxyMode.system:
        final system = _system();
        final problem = system.problem;
        if (problem != null) return ProxyDecision(reason: problem);
        if (!system.enabled) {
          return ProxyDecision(
            reason: YxPlatform.isWindows
                ? yxTr('系统代理没有打开')
                : yxTr('这台设备上没有可读的系统代理'),
            fallThrough: true,
          );
        }
        if (system.shouldBypass(url)) {
          return ProxyDecision(reason: yxTr('系统代理的例外名单里有这个地址'));
        }
        final entry = system.entryFor(url.scheme);
        if (entry == null) {
          return ProxyDecision(
              reason:
                  yxTr('系统代理没有覆盖 {scheme}（只配了别的协议）', {'scheme': url.scheme}));
        }
        final address = SystemProxy._address(entry);
        if (address == null) {
          return ProxyDecision(reason: yxTr('系统代理的设置音匣看不懂'));
        }
        return ProxyDecision(address: address);
    }
  }

  /// 交给 `HttpClient.findProxy` 的那个函数。
  String findProxy(Uri url) {
    final decision = decide(url);
    // 系统代理没开：和以前一样退回环境变量（http_proxy / https_proxy / no_proxy）。
    if (decision.fallThrough) return HttpClient.findProxyFromEnvironment(url);
    return decision.directive;
  }

  /// 连不上 [target] 时给用户的一句话（接在错误后面）。[useProxy] 是这个账号
  /// 有没有开「走代理」。没什么可说的 → null。
  ///
  /// 提示里默认对方是 Google Drive / Google 登录（国内要代理的那一个），别的
  /// 音乐源别拿它拼提示。
  String? offlineHint({required bool useProxy, required Uri target}) {
    if (!useProxy) {
      if (_settings().mode == ProxyMode.none) {
        return yxTr('这个账号没有开「走代理」，网络代理也设成了「不使用代理」，所以是直连。'
            'Google Drive 在国内通常需要代理：在「设置 → 音乐源 → 网络代理」里改成「跟随系统」或「手动填写」，'
            '再在账号的「⋯」菜单里打开「走代理」。');
      }
      return yxTr('这个账号没有开「走代理」，所以是直连。Google Drive 在国内通常需要代理：'
          '在「设置 → 音乐源 → 网络代理」里改成「跟随系统」或「手动填写」，'
          '再在账号的「⋯」菜单里打开「走代理」。');
    }
    final decision = decide(target);
    if (!decision.direct) {
      return yxTr(
        '已经经过代理 {proxy} 连接，仍然连不上：请确认代理软件在运行、当前节点可用。',
        {'proxy': decision.address!.display},
      );
    }
    if (findProxy(target) != 'DIRECT') {
      return yxTr('已经经过环境变量指定的代理连接，仍然连不上：请确认代理软件在运行、当前节点可用。');
    }
    final reason = decision.reason ?? yxTr('代理没有生效');
    return switch (_settings().mode) {
      ProxyMode.manual => yxTr(
          '{reason}。请检查「设置 → 音乐源 → 网络代理」里的地址和端口。',
          {'reason': reason},
        ),
      ProxyMode.system => yxTr(
          '{reason}。可以打开代理软件的「系统代理」开关，或者在「设置 → 音乐源 → 网络代理」里选「手动填写」。',
          {'reason': reason},
        ),
      ProxyMode.none => yxTr(
          '{reason}。Google Drive 在国内通常需要代理：在「设置 → 音乐源 → 网络代理」里改成「跟随系统」或「手动填写」。',
          {'reason': reason},
        ),
    };
  }
}
