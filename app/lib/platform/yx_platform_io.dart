// YxPlatform 的原生实现（design.md §23.4）：原样转给 dart:io 的 Platform。
// lib/ 里只有这一个文件可以直接写 `Platform.`。
import 'dart:io' show Platform;

/// 平台判断。各个取值的意思和 dart:io 的 Platform 相同；网页那一支
/// （yx_platform_stub.dart）布尔值全是假、路径分隔符是 `/`。
abstract final class YxPlatform {
  static bool get isWeb => false;

  static bool get isWindows => Platform.isWindows;

  static bool get isAndroid => Platform.isAndroid;

  static bool get isIOS => Platform.isIOS;

  static bool get isLinux => Platform.isLinux;

  static bool get isMacOS => Platform.isMacOS;

  static String get pathSeparator => Platform.pathSeparator;

  static String get operatingSystem => Platform.operatingSystem;

  static Map<String, String> get environment => Platform.environment;

  static String get resolvedExecutable => Platform.resolvedExecutable;
}
