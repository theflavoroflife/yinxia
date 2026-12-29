// Android / iOS 原生 WebView 登录 QQ 音乐并自动读取 Cookie（docs/mobile-downloader-design.md §4.2）。
//
// 通道 `yinxia/qq_web_login`：
//  - Android：`QqWebLoginBridge.kt`（系统 WebView，零第三方插件）
//  - iOS：`QqWebLoginBridge.swift`（WKWebView，零第三方插件）
// 桌面端与网页端返回 false / null，由 UI 自动走「粘贴 Cookie」或本地引导。
library;

import 'package:flutter/services.dart';

import '../platform/yx_platform.dart';

abstract final class QqWebLoginBridge {
  static const _channel = MethodChannel('yinxia/qq_web_login');

  static bool get supported => YxPlatform.isAndroid || YxPlatform.isIOS;

  /// 打开内置登录页并返回获取到的 QQ 音乐 Cookie；用户取消返回 null。
  static Future<String?> login() async {
    if (!supported) return null;
    try {
      final result = await _channel.invokeMethod<String>('login');
      final trimmed = result?.trim() ?? '';
      return trimmed.isEmpty ? null : trimmed;
    } on PlatformException catch (e) {
      if (e.code == 'cancelled') return null;
      rethrow;
    }
  }
}
