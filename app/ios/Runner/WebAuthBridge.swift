// 通道 yinxia/web_auth 的 iOS 一半（design.md §20.4 / §20.7 阶段 2）：Google Drive 登录
// 用的系统授权窗口（ASWebAuthenticationSession）。Android 不走这条路——那边由 Google Play
// 服务弹授权页（GoogleAuthBridge.kt，通道 yinxia/google_auth）；Dart 侧是
// lib/features/sources/google_auth.dart 的 SystemAuthorization。
//
// 做法和桌面一样（design.md §19.6）：回环地址 + PKCE + refresh token，用同一个「桌面
// 应用」OAuth 客户端。区别只在授权页从哪来：桌面开系统浏览器，iOS 弹系统的授权窗口。
// 授权窗口打开 Google 的页面；Google 跳回 http://127.0.0.1:端口/callback 的那一下，按
// Apple 的文档窗口多半不截（scheme 给 http 时只认和第一页同主机的跳转，design.md
// §20.6 #16）、照常加载——网页连的是 Dart 那边一直开着的回环端口，回调由它收到，然后
// 它调 dismiss 让这里把窗口关掉。万一窗口把这一跳截下来了：地址交给这里，这里原样
// 交回 Dart（不去连那个端口），同样走得通。参数校验和结局的归类在 WebAuthState.swift
// （有用例）；这里只做「通道 → 窗口 → 回话」。

import AuthenticationServices
import Flutter
import Foundation
import UIKit

final class WebAuthBridge: NSObject, ASWebAuthenticationPresentationContextProviding {
  private static let channelName = "yinxia/web_auth"

  private let channel: FlutterMethodChannel
  /// 同时只开一个授权窗口（第二次调用回 busy）。窗口要有人拿着不放，否则这个方法一
  /// 返回它就被回收、也不会再回话。
  private var session: ASWebAuthenticationSession?
  private var pending: FlutterResult?

  private init(channel: FlutterMethodChannel) {
    self.channel = channel
    super.init()
    channel.setMethodCallHandler { [weak self] call, result in
      guard let self = self else {
        result(FlutterMethodNotImplemented)
        return
      }
      self.handle(call, result: result)
    }
  }

  static func register(messenger: FlutterBinaryMessenger) -> WebAuthBridge {
    WebAuthBridge(channel: FlutterMethodChannel(name: channelName, binaryMessenger: messenger))
  }

  private func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    switch call.method {
    case "present":
      present(call.arguments, result: result)
    case "dismiss":
      // 回调已经从回环端口收到了。cancel() 会让上面那个 completion 跑一遍，报的是
      // cancelled——Dart 那边回调到手了，不当成失败。没窗口开着就什么都不回。
      if session != nil { session?.cancel() }
      result(nil)
    default:
      result(FlutterMethodNotImplemented)
    }
  }

  private func present(_ arguments: Any?, result: @escaping FlutterResult) {
    guard pending == nil else {
      result(FlutterError(code: "busy", message: "authorization window already open", details: nil))
      return
    }
    let request: WebAuthRequest
    do {
      request = try WebAuthRequest.parse(arguments)
    } catch let failure as WebAuthRequest.Failure {
      result(FlutterError(code: failure.code, message: failure.message, details: nil))
      return
    } catch {
      result(FlutterError(code: "bad_args", message: "cannot present the authorization", details: nil))
      return
    }
    let session = ASWebAuthenticationSession(
      url: request.url, callbackURLScheme: request.callbackScheme
    ) { [weak self] callback, error in
      // 窗口收工：回话一律排回主线程（FlutterResult 只能在主线程上叫；系统本来就在
      // 主线程上叫的话多绕一轮也无妨）。
      DispatchQueue.main.async {
        guard let self = self, let result = self.pending else { return }
        self.pending = nil
        self.session = nil
        // canceledLogin 是用户点了取消；别的错误（窗口没弹出来，Apple 文档里的
        // presentationInvalid）都当「没弹出来」。不按名字写 presentationInvalid：CI 的
        // SDK 里 Swift 导入不到这个成员（编不过）， canceledLogin 是有的。
        var presentationFailed = false
        if let failure = error as? ASWebAuthenticationSessionError,
          failure.code != .canceledLogin
        {
          presentationFailed = true
        }
        switch WebAuthReply.finish(callback: callback, presentationFailed: presentationFailed) {
        case .callback(let url):
          result(url.absoluteString)
        case .unavailable:
          result(FlutterError(
            code: "unavailable", message: "could not show the authorization window", details: nil))
        default:
          result(FlutterError(code: "cancelled", message: "authorization was cancelled", details: nil))
        }
      }
    }
    session.presentationContextProvider = self
    // 不开无痕模式：授权页里的账号选择会记住设备上登录过的 Google 账号，重新授权时
    // 少打一次密码。授权窗口和 Safari 不共享登录态，所以这里记的只是它自己的。
    session.prefersEphemeralWebBrowserSession = false
    pending = result
    self.session = session
    // start() 要在主线程上叫（通道的回调本来就在主线程）。
    if !session.start() {
      pending = nil
      self.session = nil
      result(FlutterError(code: "unavailable", message: "could not start the authorization window", details: nil))
    }
  }

  func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
    Self.keyWindow() ?? ASPresentationAnchor()
  }

  /// 当前在前台的窗口（工程用的是 scene：从连着的 UIWindowScene 里找 key window）。
  private static func keyWindow() -> UIWindow? {
    let windows = UIApplication.shared.connectedScenes
      .compactMap { $0 as? UIWindowScene }
      .flatMap { $0.windows }
    return windows.first(where: { $0.isKeyWindow }) ?? windows.first
  }
}
