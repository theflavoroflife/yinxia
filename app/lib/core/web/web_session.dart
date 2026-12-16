// design.md §23.3「配对」/ §23.4「网页入口怎么起来」：网页入口启动时问的那一句
// 「这个浏览器配对过没有」，配对页提交配对码、设置页解除配对这两步。
//
// 只有协议，不碰浏览器：请求都经 [WebTransport] 发。网页上那份传输层用
// package:web（browser_transport.dart），用例里用 dart:io 的那一份，所以这里的
// 分支能在原生端对着真服务测（test/core/web/web_session_test.dart）。
import 'dart:convert';

import 'package:yinxia/l10n/yx_l10n.dart';

import '../../features/webservice/web_error_codes.dart' show WebErrorCodes;
import 'web_core_client.dart';

/// 启动时问 `GET /api/session` 的三种结果，网页入口据此决定第一页画什么。
enum WebStart {
  /// 配对过：直接进主界面。
  paired,

  /// 这个浏览器还没配对，或者配对被解除了（服务回 401）：进配对页。
  unpaired,

  /// 连不上电脑上的音匣：电脑上的音匣没开、网页访问没打开、不在这个网络上，
  /// 或者那个地址上开的不是音匣。进「连不上」页。
  unreachable,
}

/// 配对页提交配对码之后的结果。
enum PairOutcome {
  /// 配对好了：服务已经把会话 cookie 下发，重新进一次就是主界面。
  ok,

  /// 配对码不对，或者已经过期（5 分钟）。
  rejected,

  /// 这个地址输错的次数太多了，服务一分钟内不再接受配对。
  blocked,

  /// 别的失败：连不上，或者服务回了个意料之外的状态。配对页提示「没配成」。
  failed,
}

/// 配对码的形状：6 位数字。服务发的就是这个形状（首位不为 0），输入框按它过滤。
final pairingCodePattern = RegExp(r'^\d{6}$');

/// 问一句「配对过没有」。连不上、回的不是 JSON 都不算配对过。
Future<WebStart> checkSession(WebTransport transport, Uri base) async {
  try {
    final response =
        await transport.request('GET', apiUri(base, 'api/session'));
    if (response.status == 200) return WebStart.paired;
    if (response.status == 401) return WebStart.unpaired;
    return WebStart.unreachable;
  } on Object {
    return WebStart.unreachable;
  }
}

/// 拿配对码换一个会话。[code] 原样交给服务去判（空格由服务去掉）；
/// [name] 是这台浏览器在电脑那边的「已配对的浏览器」名单里的名字，空串按
/// 「浏览器」算。
Future<PairOutcome> pairWithCode(
  WebTransport transport,
  Uri base,
  String code, {
  String? name,
}) async {
  final trimmed = name?.trim() ?? '';
  final label = trimmed.isEmpty ? yxTr('浏览器') : trimmed;
  try {
    final response = await transport.request(
      'POST',
      apiUri(base, 'api/pair'),
      headers: const <String, String>{'content-type': 'application/json'},
      body: jsonEncode(<String, String>{'code': code, 'name': label}),
    );
    if (response.status == 200) return PairOutcome.ok;
    // 服务拒绝的两种都带着信封（web_envelope.dart）；按信封里的 code 分，不按
    // HTTP 状态——403 还可能是「请求来自别的网页」（同源的网页碰不到）。
    final error = _envelopeCode(response.body);
    return switch (error) {
      WebErrorCodes.pairingRejected => PairOutcome.rejected,
      WebErrorCodes.tooManyRequests => PairOutcome.blocked,
      _ => PairOutcome.failed,
    };
  } on Object {
    return PairOutcome.failed;
  }
}

/// 解除配对（`POST /api/unpair`）：服务作废这个浏览器的会话、让它把 cookie
/// 删掉。成不成都回配对页——令牌已经作废，或者服务已经不在了。
Future<void> unpairBrowser(WebTransport transport, Uri base) async {
  try {
    await transport.request('POST', apiUri(base, 'api/unpair'));
  } on Object {
    // 见上：失败和成功对界面是一回事。
  }
}

String? _envelopeCode(String body) {
  try {
    final decoded = jsonDecode(body);
    if (decoded is Map<String, dynamic> && decoded['ok'] == false) {
      final error = decoded['error'];
      if (error is Map<String, dynamic> && error['code'] is String) {
        return error['code'] as String;
      }
    }
  } on Object {
    // 不是 JSON：当没有信封
  }
  return null;
}
