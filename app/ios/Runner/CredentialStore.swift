// 通道 yinxia/credentials 里不碰 Flutter / UIKit 的那一半（design.md §19.4 / §20.4 / §20.7
// 阶段 2）：校验 Dart 传来的参数、调系统钥匙串、把 Security 框架的状态码归成 Dart 认的
// 两个错误码。真正接通道的那一半在 CredentialBridge.swift。
//
// 和另外两端是同一套契约（lib/features/sources/credential_store.dart；Windows 在
// windows/runner/flutter_window.cpp，Android 在 CredentialBridge.kt）：
//   read   {id}                 → String（JSON 文本）| nil（没有这一条）
//   write  {id, value: String}  → null
//   delete {id}                 → null（本来就没有也算成功）
// 参数不对回 invalid_arg，钥匙串读不到 / 写不进回 credential_error。
//
// 这个文件只 import Foundation 和 Security——是为了能在 macOS 上用 swiftc 单独编出来跑
// 用例（app/ios/bridge_tests）。Security 框架在 macOS 上也有，所以用例能用真的钥匙串把
// 存、取、删走一遍（哪些只能在真机上验见 design.md §20.4 的阶段 2 落地注）。

import Foundation
import Security

/// 一条凭证的存放处：线上是钥匙串，用例换成内存实现。value 是 Dart 那边拼好的 JSON
/// 文本（{username, password}），这一层不看内容。
protocol CredentialVault {
  /// 没有这一条回 nil。
  func read(_ id: String) throws -> String?
  /// 已经有就覆盖。
  func write(_ id: String, value: String) throws
  /// 本来就没有也算成功。
  func delete(_ id: String) throws
}

/// Security 框架回了一个既不是「成功」也不是「没有这一条」的状态码。
struct CredentialFailure: Error {
  let status: OSStatus
}

/// 钥匙串里的「通用密码」项：service 固定，account = id。
///
/// 可取性用 `kSecAttrAccessibleAfterFirstUnlock`：手机第一次解锁之后，锁屏着继续播放、
/// 后台同步的时候也读得到（缺省的 WhenUnlocked 在锁屏时读不了）。钥匙串按 App 的签名
/// 隔离——换一个 Apple ID 重签之后，以前存的条目读不到，read 回 nil，Dart 那边当作
/// 「没存过」，用户重新输一次密码就行。
struct KeychainCredentialVault: CredentialVault {
  let service: String
  /// `kSecAttrAccessible…` 之一的取值；nil = 不设，用系统的缺省。
  let accessible: Any?

  init(service: String = "yinxia.credentials",
       accessible: Any? = kSecAttrAccessibleAfterFirstUnlock) {
    self.service = service
    self.accessible = accessible
  }

  private func query(_ id: String) -> [String: Any] {
    [
      kSecClass as String: kSecClassGenericPassword,
      kSecAttrService as String: service,
      kSecAttrAccount as String: id,
    ]
  }

  func read(_ id: String) throws -> String? {
    var lookup = query(id)
    lookup[kSecReturnData as String] = true
    lookup[kSecMatchLimit as String] = kSecMatchLimitOne
    var item: CFTypeRef?
    let status = SecItemCopyMatching(lookup as CFDictionary, &item)
    switch status {
    case errSecSuccess:
      guard let data = item as? Data, let text = String(data: data, encoding: .utf8) else {
        throw CredentialFailure(status: errSecDecode)
      }
      return text
    case errSecItemNotFound:
      return nil
    default:
      throw CredentialFailure(status: status)
    }
  }

  func write(_ id: String, value: String) throws {
    var attributes: [String: Any] = [kSecValueData as String: Data(value.utf8)]
    if let accessible = accessible {
      attributes[kSecAttrAccessible as String] = accessible
    }
    // 先改、没有再添：同一个 account 不会出现两份。
    let status = SecItemUpdate(query(id) as CFDictionary, attributes as CFDictionary)
    if status == errSecItemNotFound {
      var item = query(id)
      for (key, attribute) in attributes {
        item[key] = attribute
      }
      let added = SecItemAdd(item as CFDictionary, nil)
      guard added == errSecSuccess else { throw CredentialFailure(status: added) }
      return
    }
    guard status == errSecSuccess else { throw CredentialFailure(status: status) }
  }

  func delete(_ id: String) throws {
    let status = SecItemDelete(query(id) as CFDictionary)
    guard status == errSecSuccess || status == errSecItemNotFound else {
      throw CredentialFailure(status: status)
    }
  }
}

/// 通道一次调用的结局。CredentialBridge 只把它翻译成 FlutterResult。
enum CredentialReply: Equatable {
  /// read：存着的文本；nil = 没有这一条。
  case value(String?)
  /// write / delete 成功。
  case done
  case failed(code: String, message: String)
  /// 方法名不认识。
  case notImplemented

  /// 失败时的错误码；别的结局是 nil。
  var errorCode: String? {
    if case .failed(let code, _) = self { return code }
    return nil
  }
}

/// 通道的全部逻辑：参数 → 校验 → 存放处 → 结局。存放处能换，所以每条分支都能在用例里
/// 走到。
enum CredentialChannel {
  /// 和 Windows / Android 同一条校验：36 位十六进制加连字符（账号 id 是 UUID）。id 在
  /// Android 那边当文件名、在 Windows 那边拼进凭证的目标名，所以不放开别的字符。
  static func acceptsId(_ id: String) -> Bool {
    if id.utf8.count != 36 { return false }
    return id.utf8.allSatisfy { byte in
      (48...57).contains(byte) || (65...70).contains(byte) || (97...102).contains(byte)
        || byte == 45
    }
  }

  static func reply(to method: String, arguments: Any?, vault: CredentialVault) -> CredentialReply {
    let map = arguments as? [String: Any]
    guard let id = map?["id"] as? String, acceptsId(id) else {
      return .failed(code: "invalid_arg", message: "账号 ID 无效")
    }
    do {
      switch method {
      case "read":
        return .value(try vault.read(id))
      case "write":
        guard let value = map?["value"] as? String else {
          return .failed(code: "invalid_arg", message: "没有要保存的内容")
        }
        try vault.write(id, value: value)
        return .done
      case "delete":
        try vault.delete(id)
        return .done
      default:
        return .notImplemented
      }
    } catch let failure as CredentialFailure {
      return .failed(
        code: "credential_error",
        message: "iOS 无法访问钥匙串（OSStatus \(failure.status)）")
    } catch {
      return .failed(code: "credential_error", message: "iOS 无法访问钥匙串")
    }
  }
}
