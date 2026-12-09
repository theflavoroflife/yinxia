// 通道 yinxia/web_auth 里不碰 UIKit / Flutter 的那一半（design.md §20.4 / §20.7 阶段 2）：
// 系统授权窗口（ASWebAuthenticationSession）一次调用的参数怎么校验、窗口怎么结束的
// 归成回给 Dart 的几种结局。真正弹窗口的那一半在 WebAuthBridge.swift。
//
// 通道的契约（Dart 侧是 lib/features/sources/google_auth.dart 的 SystemAuthorization）：
//   present {url: String, scheme: String} → String（Google 跳回来的那个地址）
//   dismiss {} → nil（回调已经从回环端口收到了，把窗口关掉；没窗口开着就什么都不做）
// 错误码：bad_args（参数不对）、busy（已经开着一个窗口）、cancelled（用户点了取消，
// 或者窗口关掉了没跳回来）、unavailable（窗口弹不出来）。
//
// 这个文件只 import Foundation——理由同 MediaState.swift（在 macOS 上用 swiftc 单独编出来
// 跑用例，app/ios/bridge_tests）。

import Foundation

/// present 的一次请求。[url] 是授权窗口打开的第一页，只认 https（Google 的授权页）；
/// [callbackScheme] 是回调地址的 scheme（回环地址是 http）。按 Apple 的文档，scheme 给
/// http 时窗口只认「和第一页同 scheme 同主机」的跳转，所以 Google 跳回 127.0.0.1 的那
/// 一下窗口多半不截、照常加载——回调由 Dart 那边的回环端口收到（design.md §20.6 #16）。
/// 这里照样把 scheme 交给窗口：万一系统截下来了，地址会交给 Dart，也走得通。
struct WebAuthRequest: Equatable {
  var url: URL
  var callbackScheme: String

  enum Failure: Error {
    case badArguments

    var code: String { "bad_args" }
    var message: String { "expected {url: https…, scheme: …}" }
  }

  static func parse(_ arguments: Any?) throws -> WebAuthRequest {
    let map = arguments as? [String: Any]
    guard let text = map?["url"] as? String,
      let url = URL(string: text),
      url.scheme?.lowercased() == "https",
      let host = url.host, !host.isEmpty,
      let scheme = map?["scheme"] as? String,
      isScheme(scheme)
    else {
      throw Failure.badArguments
    }
    return WebAuthRequest(url: url, callbackScheme: scheme.lowercased())
  }

  /// RFC 3986 的 scheme：一个字母开头，后面是字母、数字、`+` `-` `.`。
  static func isScheme(_ scheme: String) -> Bool {
    guard let first = scheme.utf8.first, (65...90).contains(first) || (97...122).contains(first)
    else {
      return false
    }
    return scheme.utf8.dropFirst().allSatisfy { byte in
      (48...57).contains(byte) || (65...90).contains(byte) || (97...122).contains(byte)
        || byte == 43 || byte == 45 || byte == 46
    }
  }
}

/// 通道一次调用的结局。WebAuthBridge 只把它翻译成 FlutterResult。
enum WebAuthReply: Equatable {
  /// Google 跳回来了：跳回来的那个地址（验 state、取授权码都在 Dart 那边）。
  case callback(URL)
  /// 用户点了取消，或者窗口关掉了没跳回来。
  case cancelled
  /// 窗口没弹出来（没有可用的窗口、系统拒绝）。
  case unavailable
  /// 已经开着一个授权窗口。
  case busy
  /// 方法名不认识。
  case notImplemented

  /// 失败时的错误码；别的结局是 nil。
  var errorCode: String? {
    switch self {
    case .callback, .notImplemented: return nil
    case .cancelled: return "cancelled"
    case .unavailable: return "unavailable"
    case .busy: return "busy"
    }
  }

  /// 窗口收工时交给我们的两样东西：跳回来的地址和「系统说窗口弹不出来」
  /// （ASWebAuthenticationSessionError.presentationInvalid）。地址在手就以它为准；没有
  /// 地址又不是弹不出来，就是用户取消了。
  static func finish(callback: URL?, presentationFailed: Bool) -> WebAuthReply {
    if let callback = callback { return .callback(callback) }
    return presentationFailed ? .unavailable : .cancelled
  }
}
