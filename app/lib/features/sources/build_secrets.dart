// design.md §19.2 #25 / §19.6：构建期密钥。百度网盘 AppKey / SecretKey 和可选的
// Google 桌面应用 OAuth 客户端都不进仓库：构建时用
// `--dart-define-from-file=app/dart_defines.local.json`（已 gitignore，仓库里
// 放一份值留空的 dart_defines.example.json）或 GitHub Secrets 传进来，这里集中读取。
//
// `String.fromEnvironment` 只认编译期常量，所以键名写死在这里：
//   YINXIA_BAIDU_APP_KEY / YINXIA_BAIDU_SECRET_KEY / YINXIA_BAIDU_APP_NAME
//   YINXIA_GOOGLE_CLIENT_ID / YINXIA_GOOGLE_CLIENT_SECRET
library;

import 'google_auth.dart' show GoogleClient;

/// 百度网盘开放平台的一个应用。AppKey / SecretKey 对应设备码授权里的
/// `client_id` / `client_secret`；应用名是网盘里 `/apps/<应用名>` 那一层
/// 的名字（§19.5.3）。
class BaiduApp {
  const BaiduApp({
    required this.appKey,
    required this.secretKey,
    required this.appName,
  });

  final String appKey;
  final String secretKey;
  final String appName;

  /// 这个构建带没带百度网盘的应用配置。三项缺一不可——没有应用名连路径都
  /// 拼不出来。
  static BaiduApp? get environment {
    const appKey = String.fromEnvironment('YINXIA_BAIDU_APP_KEY');
    const secretKey = String.fromEnvironment('YINXIA_BAIDU_SECRET_KEY');
    const appName = String.fromEnvironment('YINXIA_BAIDU_APP_NAME');
    if (appKey.isEmpty || secretKey.isEmpty || appName.isEmpty) return null;
    return const BaiduApp(
        appKey: appKey, secretKey: secretKey, appName: appName);
  }
}

/// 可选的构建期内置 Google 桌面应用 OAuth 客户端（GitHub Secrets /
/// `app/dart_defines.local.json` 注入，不进仓库）。
/// 配置后，Windows / Android / iOS 点「连接 Google Drive」直接一步弹 Google 登录，
/// 无需在手机上寻找或导入 `.json` 文件；未配置时自动回退到导入/粘贴 JSON 弹窗。
GoogleClient? get builtInGoogleDesktopClient {
  const id = String.fromEnvironment('YINXIA_GOOGLE_CLIENT_ID');
  const secret = String.fromEnvironment('YINXIA_GOOGLE_CLIENT_SECRET');
  if (id.isEmpty ||
      !id.endsWith('.apps.googleusercontent.com') ||
      secret.isEmpty) {
    return null;
  }
  return (id: id, secret: secret);
}
