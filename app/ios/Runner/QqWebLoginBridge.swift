// 通道 yinxia/qq_web_login 的 iOS 实现：弹出轻量原生 WKWebView 登录 QQ 音乐
// 并自动从 websiteDataStore.httpCookieStore 读取 `.qq.com` / `y.qq.com` Cookie。
// 零第三方插件。

import Flutter
import UIKit
import WebKit

final class QqWebLoginBridge: NSObject {
  private static let channelName = "yinxia/qq_web_login"

  private let channel: FlutterMethodChannel
  private var pending: FlutterResult?
  private weak var presentedNav: UINavigationController?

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

  static func register(messenger: FlutterBinaryMessenger) -> QqWebLoginBridge {
    QqWebLoginBridge(channel: FlutterMethodChannel(name: channelName, binaryMessenger: messenger))
  }

  private func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    switch call.method {
    case "login":
      presentLogin(result: result)
    default:
      result(FlutterMethodNotImplemented)
    }
  }

  private func presentLogin(result: @escaping FlutterResult) {
    guard pending == nil else {
      result(FlutterError(code: "busy", message: "login dialog already open", details: nil))
      return
    }
    guard let presenter = Self.topViewController() else {
      result(FlutterError(code: "unavailable", message: "no view controller available", details: nil))
      return
    }
    pending = result
    let vc = QqLoginViewController { [weak self] cookie in
      self?.finish(cookie: cookie)
    }
    let nav = UINavigationController(rootViewController: vc)
    nav.modalPresentationStyle = .pageSheet
    nav.presentationController?.delegate = vc
    presentedNav = nav
    presenter.present(nav, animated: true)
  }

  private func finish(cookie: String?) {
    DispatchQueue.main.async { [weak self] in
      guard let self = self, let result = self.pending else { return }
      self.pending = nil
      self.presentedNav?.dismiss(animated: true)
      self.presentedNav = nil
      if let cookie = cookie, !cookie.isEmpty {
        result(cookie)
      } else {
        result(FlutterError(code: "cancelled", message: "login cancelled", details: nil))
      }
    }
  }

  private static func topViewController() -> UIViewController? {
    let windows = UIApplication.shared.connectedScenes
      .compactMap { $0 as? UIWindowScene }
      .flatMap { $0.windows }
    let key = windows.first(where: { $0.isKeyWindow }) ?? windows.first
    var top = key?.rootViewController
    while let presented = top?.presentedViewController {
      top = presented
    }
    return top
  }
}

private final class QqLoginViewController: UIViewController, WKNavigationDelegate, UIAdaptivePresentationControllerDelegate {
  private let completion: (String?) -> Void
  private var webView: WKWebView!
  private var completed = false

  init(completion: @escaping (String?) -> Void) {
    self.completion = completion
    super.init(nibName: nil, bundle: nil)
  }

  required init?(coder: NSCoder) {
    fatalError("init(coder:) has not been implemented")
  }

  override func viewDidLoad() {
    super.viewDidLoad()
    title = "登录 QQ 音乐"
    edgesForExtendedLayout = []
    view.backgroundColor = .systemBackground
    let appearance = UINavigationBarAppearance()
    appearance.configureWithOpaqueBackground()
    appearance.backgroundColor = .systemBackground
    navigationController?.navigationBar.standardAppearance = appearance
    navigationController?.navigationBar.scrollEdgeAppearance = appearance

    navigationItem.leftBarButtonItem = UIBarButtonItem(
      title: "取消", style: .plain, target: self, action: #selector(onCancel)
    )
    navigationItem.rightBarButtonItem = UIBarButtonItem(
      title: "读取凭证", style: .done, target: self, action: #selector(onReadCookie)
    )

    let config = WKWebViewConfiguration()
    webView = WKWebView(frame: .zero, configuration: config)
    webView.translatesAutoresizingMaskIntoConstraints = false
    webView.navigationDelegate = self
    view.addSubview(webView)
    NSLayoutConstraint.activate([
      webView.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
      webView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
      webView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
      webView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
    ])

    // 直开 QQ 音乐官方 OAuth 移动 H5 登录入口（服务端会下发带 h5sig 签名的 style=35 登录页），
    // 登录完成后自动跳回 y.qq.com 并写入 .qq.com Cookie。
    if let url = URL(string: "https://graph.qq.com/oauth2.0/authorize?response_type=code&client_id=100497308&redirect_uri=https%3A%2F%2Fy.qq.com%2Fportal%2Fwx_redirect.html%3Flogin_type%3D1&state=yinxia&display=mobile") {
      webView.load(URLRequest(url: url))
    }
  }

  @objc private func onCancel() {
    complete(nil)
  }

  @objc private func onReadCookie() {
    collectCookies { [weak self] cookie in
      if !cookie.isEmpty {
        self?.complete(cookie)
      }
    }
  }

  func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
    collectCookies { [weak self] cookie in
      if Self.hasLoginKeys(cookie) {
        self?.complete(cookie)
      }
    }
  }

  func presentationControllerDidDismiss(_ presentationController: UIPresentationController) {
    complete(nil)
  }

  private func collectCookies(handler: @escaping (String) -> Void) {
    webView.configuration.websiteDataStore.httpCookieStore.getAllCookies { cookies in
      var map: [String: String] = [:]
      for c in cookies {
        let domain = c.domain.lowercased()
        if domain.contains("qq.com") && !c.name.isEmpty && !c.value.isEmpty {
          map[c.name] = c.value
        }
      }
      let joined = map.map { "\($0.key)=\($0.value)" }.joined(separator: "; ")
      handler(joined)
    }
  }

  private static func hasLoginKeys(_ cookie: String) -> Bool {
    let hasKey = cookie.contains("qqmusic_key=") ||
      cookie.contains("qm_keyst=") ||
      cookie.contains("p_skey=") ||
      cookie.contains("skey=")
    let hasUser = cookie.contains("uin=") || cookie.contains("wxuin=") || cookie.contains("wxunionid=")
    return hasKey && hasUser
  }

  private func complete(_ cookie: String?) {
    guard !completed else { return }
    completed = true
    completion(cookie)
  }
}
