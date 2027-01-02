// 应用版本号（设置页「关于」显示用）。必须和 pubspec.yaml 的 version
// 「+」前半段一致——test/app_version_test.dart 钉住；CI 打 v* 标签时也会
// 核对标签 == v<pubspec 版本>（.github/workflows/windows.yml）。
const appVersion = '0.7.12';
