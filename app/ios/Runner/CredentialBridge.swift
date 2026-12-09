// 通道 yinxia/credentials 的 iOS 一半（design.md §19.4 / §20.4 / §20.7 阶段 2）：WebDAV
// 的用户名密码、百度和 Google 的令牌、投递箱同步的密钥都经它存进系统钥匙串。Android
// 那边是 CredentialBridge.kt，Windows 那边在 windows/runner/flutter_window.cpp；Dart 侧
// 的调用不变（lib/features/sources/credential_store.dart 的 SecureCredentialStore）。
//
// 校验、错误码归类和钥匙串的读写在 CredentialStore.swift（有用例）；这里只做
// 「通道 → 那边的函数 → 回话」。

import Flutter
import Foundation

final class CredentialBridge: NSObject {
  private static let channelName = "yinxia/credentials"

  private let channel: FlutterMethodChannel
  private let vault: CredentialVault

  private init(channel: FlutterMethodChannel, vault: CredentialVault) {
    self.channel = channel
    self.vault = vault
    super.init()
    channel.setMethodCallHandler { [weak self] call, result in
      guard let self = self else {
        result(FlutterMethodNotImplemented)
        return
      }
      self.handle(call, result: result)
    }
  }

  static func register(messenger: FlutterBinaryMessenger) -> CredentialBridge {
    CredentialBridge(
      channel: FlutterMethodChannel(name: channelName, binaryMessenger: messenger),
      vault: KeychainCredentialVault())
  }

  private func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    let reply = CredentialChannel.reply(to: call.method, arguments: call.arguments, vault: vault)
    switch reply {
    case .value(let text):
      result(text)
    case .done:
      result(nil)
    case .failed(let code, let message):
      result(FlutterError(code: code, message: message, details: nil))
    case .notImplemented:
      result(FlutterMethodNotImplemented)
    }
  }
}
