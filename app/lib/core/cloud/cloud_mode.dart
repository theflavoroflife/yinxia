// design.md §24.5：网页端启动模式判定与构建期 Google Web Client ID 常量。
// 纯 Dart，不依赖 package:web，给 web_main.dart 和单元测试共用。
library;

/// 编译期可选注入的 Google OAuth「Web 应用」Client ID（GitHub Actions secret）。
/// 留空时用户可以在云端引导页手动填入，保存在浏览器的 localStorage 里。
const kGoogleWebClientId =
    String.fromEnvironment('YINXIA_GOOGLE_WEB_CLIENT_ID');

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
