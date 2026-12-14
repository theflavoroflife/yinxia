// YxPlatform 的网页实现（design.md §23.4）：网页上没有 dart:io，平台判断全部
// 回答「不是」。用到这些值的地方在网页上要么不编进来（走不到），要么本来就是
// 「是桌面 / 是手机才做」的分支——全是假，正好都不做。
abstract final class YxPlatform {
  static bool get isWeb => true;

  static bool get isWindows => false;

  static bool get isAndroid => false;

  static bool get isIOS => false;

  static bool get isLinux => false;

  static bool get isMacOS => false;

  /// 网页上的地址一律用 `/`。
  static String get pathSeparator => '/';

  static String get operatingSystem => 'web';

  /// 网页上没有环境变量。
  static Map<String, String> get environment => const {};

  /// 网页上没有「可执行文件」。用到它的代码都在原生那一支，这里只是让开关
  /// 文件的两边同名——真在网页上调到，要的是一个说得清楚的错误，不是编不过。
  static String get resolvedExecutable => throw UnsupportedError('网页上没有可执行文件');
}
