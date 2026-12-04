// design.md §19.2 #25 / §19.6：构建期密钥。百度网盘的 AppKey / SecretKey 是
// 开发者在开放平台注册应用时拿到的，不进仓库：构建时用
// `--dart-define-from-file=app/dart_defines.local.json`（已 gitignore，仓库里
// 放一份值留空的 dart_defines.example.json）传进来，这里集中读取。缺了对应
// 适配器在 UI 里显示「此构建未配置」并禁用（providers.baiduSupportedProvider）。
//
// `String.fromEnvironment` 只认编译期常量，所以键名写死在这里：
//   YINXIA_BAIDU_APP_KEY / YINXIA_BAIDU_SECRET_KEY / YINXIA_BAIDU_APP_NAME
// Google 桌面端不用这一套：它走用户现选的 OAuth JSON 文件（§19.6 桌面流程）。
library;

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
