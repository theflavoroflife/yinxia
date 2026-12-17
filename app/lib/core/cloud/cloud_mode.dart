// design.md §24.5 / §24.8：网页端启动模式判定、构建期配置常量与 Cloudflare Worker
// OAuth 回调解析。纯 Dart，不依赖 package:web，给 web_main.dart 和单元测试共用。
library;

import 'dart:convert';

import 'package:yinxia/l10n/yx_l10n.dart';

/// 编译期可选注入的 Google OAuth「Web 应用」Client ID（GitHub Actions secret）。
/// 留空时用户可以在云端引导页手动填入，保存在浏览器的 localStorage 里。
const kGoogleWebClientId =
    String.fromEnvironment('YINXIA_GOOGLE_WEB_CLIENT_ID');

/// 编译期可选注入的 Cloudflare Worker OAuth 续期服务地址（GitHub Actions secret）。
/// 形如 `https://yinxia-oauth.xxx.workers.dev`；留空时用户也可在引导页手动填写，
/// 或不填继续使用纯前端 GIS 模式。
const kAuthWorkerUrl = String.fromEnvironment('YINXIA_AUTH_WORKER_URL');

/// 编译期是否默认以静态云端模式启动（例如 GitHub Pages 部署 workflow 设为 true）。
const kWebCloudDefault = bool.fromEnvironment('YINXIA_WEB_CLOUD_DEFAULT');

/// 判断当前页面是否应直接进入「Google Drive 静态云端模式」（§24.5）。
///
/// 规则：
///   1. URL 查询参数 `?mode=local` 显式走本地电脑网页服务；
///   2. URL 查询参数 `?mode=drive` 显式走云端模式；
///   3. 托管在 `*.github.io` 或编译期设为云端默认时走云端模式；
///   4. 否则看上次在 localStorage 里记下的选择（[savedMode] == `'drive'`）。
bool shouldStartCloudMode(
  Uri base, {
  bool buildDefault = kWebCloudDefault,
  String? savedMode,
}) {
  final q = base.queryParameters['mode']?.toLowerCase();
  if (q == 'local') return false;
  if (q == 'drive') return true;
  if (buildDefault) return true;
  final host = base.host.toLowerCase();
  if (host == 'github.io' || host.endsWith('.github.io')) return true;
  return savedMode == 'drive';
}

/// 校验并规范化 Cloudflare Worker 根地址（去掉末尾 `/`、query 与 fragment）。
/// 只接受 `https://`（或本机调试的 `http://localhost` / `http://127.0.0.1`），非法返回 null。
Uri? normalizeWorkerBaseUri(String raw) {
  final trimmed = raw.trim();
  if (trimmed.isEmpty) return null;
  final uri = Uri.tryParse(trimmed);
  if (uri == null || !uri.hasAuthority || uri.host.isEmpty) return null;
  final scheme = uri.scheme.toLowerCase();
  final host = uri.host.toLowerCase();
  final isLocalHttp =
      scheme == 'http' && (host == 'localhost' || host == '127.0.0.1');
  if (scheme != 'https' && !isLocalHttp) return null;
  final cleanPath = uri.path.replaceAll(RegExp(r'/+$'), '');
  return Uri(
    scheme: scheme,
    host: uri.host,
    port: uri.hasPort ? uri.port : null,
    path: cleanPath,
  );
}

/// 拼出跳转到 Worker `/oauth/login` 的地址。
Uri buildWorkerLoginUri(
  Uri workerBase, {
  required Uri returnTo,
  required String state,
}) {
  final cleanReturn = returnTo.removeFragment();
  return workerBase.replace(
    path: '${workerBase.path}/oauth/login',
    queryParameters: {
      'return_to': cleanReturn.toString(),
      'state': state,
    },
  );
}

/// 拼出探测 Worker 可达性的 `/health` 地址。
Uri buildWorkerHealthUri(Uri workerBase) =>
    workerBase.replace(path: '${workerBase.path}/health');

/// 判定 `/health` 响应是否证明该 Worker 正常工作且 CORS 已放行。
bool isWorkerHealthResponseOk(int status, String body) {
  if (status != 200) return false;
  try {
    final decoded = jsonDecode(body);
    return decoded is Map && decoded['ok'] == true;
  } on Object {
    return false;
  }
}

/// 判定上一次 Worker 探活缓存是否仍然有效：
///   - `reachable == true`：本会话已确认可达，直接复用；
///   - `reachable == false`：仅在 [failureCooldownMs]（默认 60 秒）内短路，
///     避免刷新或代理短暂抖动把整页会话永久锁死在降级态。
bool isWorkerProbeCacheValid({
  required bool? reachable,
  required int probedAtMs,
  required int nowMs,
  int failureCooldownMs = 60 * 1000,
}) {
  if (reachable == null) return false;
  if (reachable) return true;
  if (probedAtMs <= 0) return false;
  final elapsed = nowMs - probedAtMs;
  return elapsed >= 0 && elapsed < failureCooldownMs;
}

/// 计算下一次后台静默预续期的延迟（毫秒）：
/// 在访问令牌到期前 [leadMs]（默认 5 分钟）提前向 Worker 换新令牌；
/// 若剩余时间已不足 [leadMs]，返回 [minDelayMs]（默认 15 秒）防止紧凑死循环。
int? computeProactiveRefreshDelayMs(
  int expiresAtMs,
  int nowMs, {
  int leadMs = 5 * 60 * 1000,
  int minDelayMs = 15 * 1000,
}) {
  if (expiresAtMs <= 0) return null;
  final remaining = expiresAtMs - leadMs - nowMs;
  return remaining > minDelayMs ? remaining : minDelayMs;
}

/// Worker OAuth 回调经 URL `#fragment` 带回的结果。
class WorkerAuthRedirect {
  const WorkerAuthRedirect.success({
    required this.state,
    required this.accessToken,
    required this.expiresInSec,
    this.refreshTicket,
  }) : error = null;

  const WorkerAuthRedirect.error(this.error)
      : state = null,
        accessToken = null,
        expiresInSec = 0,
        refreshTicket = null;

  final String? state;
  final String? accessToken;
  final int expiresInSec;
  final String? refreshTicket;
  final String? error;

  bool get isError => error != null;
}

/// 解析 `window.location.hash` 里由 Worker 写入的 `#yinxia_auth=...` 或 `#yinxia_auth_error=...`。
/// 不含音匣回调前缀时返回 null。
WorkerAuthRedirect? parseWorkerAuthFragment(String rawFragment) {
  final frag =
      rawFragment.startsWith('#') ? rawFragment.substring(1) : rawFragment;
  if (frag.isEmpty) return null;

  const errPrefix = 'yinxia_auth_error=';
  if (frag.startsWith(errPrefix)) {
    final rawMsg = frag.substring(errPrefix.length);
    try {
      return WorkerAuthRedirect.error(Uri.decodeComponent(rawMsg));
    } on Object {
      return WorkerAuthRedirect.error(rawMsg);
    }
  }

  const okPrefix = 'yinxia_auth=';
  if (!frag.startsWith(okPrefix)) return null;
  final encoded = frag.substring(okPrefix.length).trim();
  if (encoded.isEmpty) {
    return WorkerAuthRedirect.error(yxTr('登录回调数据为空'));
  }
  try {
    final normalized = base64Url.normalize(encoded);
    final decoded = jsonDecode(utf8.decode(base64Url.decode(normalized)));
    if (decoded is! Map<String, dynamic>) {
      return WorkerAuthRedirect.error(yxTr('登录回调格式无效'));
    }
    final state = decoded['state'] as String? ?? '';
    final accessToken = decoded['access_token'] as String? ?? '';
    final expRaw = decoded['expires_in'];
    final expiresIn = expRaw is num ? expRaw.toInt() : 3600;
    final ticketRaw = decoded['ticket'];
    final ticket =
        ticketRaw is String && ticketRaw.isNotEmpty ? ticketRaw : null;
    if (accessToken.isEmpty) {
      return WorkerAuthRedirect.error(yxTr('Worker 未返回访问令牌'));
    }
    return WorkerAuthRedirect.success(
      state: state,
      accessToken: accessToken,
      expiresInSec: expiresIn > 0 ? expiresIn : 3600,
      refreshTicket: ticket,
    );
  } on Object {
    return WorkerAuthRedirect.error(yxTr('无法解析登录回调数据'));
  }
}
