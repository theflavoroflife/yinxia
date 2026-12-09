// Runner/CredentialStore.swift 的用例（入口在 main.swift）：参数校验和错误码用内存实现
// 把每条分支走到；钥匙串的存、取、删用真的 Security 框架走一遍。

import Foundation
import Security

private final class MemoryVault: CredentialVault {
  var items: [String: String] = [:]
  /// 不为 nil 时每次调用都抛这个状态码（当作钥匙串打不开）。
  var failingStatus: OSStatus?

  func read(_ id: String) throws -> String? {
    if let status = failingStatus { throw CredentialFailure(status: status) }
    return items[id]
  }

  func write(_ id: String, value: String) throws {
    if let status = failingStatus { throw CredentialFailure(status: status) }
    items[id] = value
  }

  func delete(_ id: String) throws {
    if let status = failingStatus { throw CredentialFailure(status: status) }
    items.removeValue(forKey: id)
  }
}

private let account = "01234567-89ab-4cde-8f01-23456789abcd"

func testCredentialArguments() throws {
  let vault = MemoryVault()

  // read / write / delete 的来回。
  expectEqual(CredentialChannel.reply(to: "read", arguments: ["id": account], vault: vault),
    .value(nil), "没有这一条时回 nil")
  let saved = "{\"username\":\"a\",\"password\":\"b\"}"
  expectEqual(
    CredentialChannel.reply(to: "write", arguments: ["id": account, "value": saved], vault: vault),
    .done, "write")
  expectEqual(CredentialChannel.reply(to: "read", arguments: ["id": account], vault: vault),
    .value(saved), "写进去的原样读回")
  expectEqual(
    CredentialChannel.reply(to: "write", arguments: ["id": account, "value": "改过了"], vault: vault),
    .done, "再写一次")
  expectEqual(vault.items[account], "改过了", "再写一次是覆盖")
  expectEqual(CredentialChannel.reply(to: "delete", arguments: ["id": account], vault: vault),
    .done, "delete")
  expectEqual(CredentialChannel.reply(to: "delete", arguments: ["id": account], vault: vault),
    .done, "本来就没有也算成功")
  expectEqual(CredentialChannel.reply(to: "read", arguments: ["id": account], vault: vault),
    .value(nil), "删掉之后读不到")

  // id 的形状：和 Windows / Android 同一条校验。
  expect(CredentialChannel.acceptsId(account), "UUID 形状的 id")
  expect(!CredentialChannel.acceptsId("sync-mailbox-key"), "不是 UUID 形状的 id")
  expect(!CredentialChannel.acceptsId(""), "空 id")
  expect(!CredentialChannel.acceptsId("01234567-89ab-4cde-8f01-23456789abcg"),
    "36 位但有一位不是十六进制")
  expect(!CredentialChannel.acceptsId("../" + account), "带路径的 id")
  let empty: [String: Any] = [:]
  let badArguments: [Any?] = [
    nil, "x", ["id": 1], ["id": "../escape"], ["id": account + "x"], empty,
  ]
  for bad in badArguments {
    let reply = CredentialChannel.reply(to: "read", arguments: bad, vault: vault)
    expectEqual(reply.errorCode, "invalid_arg", "参数不对时回 invalid_arg：\(String(describing: bad))")
  }
  expectEqual(
    CredentialChannel.reply(to: "write", arguments: ["id": account], vault: vault).errorCode,
    "invalid_arg", "write 缺 value")

  // 方法名不认识：交回给 Flutter（MissingPluginException 那一类）。
  expectEqual(CredentialChannel.reply(to: "dump", arguments: ["id": account], vault: vault),
    .notImplemented, "不认识的方法")
}

func testCredentialKeychainFailure() throws {
  let vault = MemoryVault()
  vault.failingStatus = errSecInteractionNotAllowed
  for method in ["read", "write", "delete"] {
    let args: [String: Any] = ["id": account, "value": "x"]
    let reply = CredentialChannel.reply(to: method, arguments: args, vault: vault)
    expectEqual(reply.errorCode, "credential_error", "\(method) 时钥匙串打不开")
    if case .failed(_, let message) = reply {
      expect(message.contains("-25308"), "提示里带状态码：\(message)")
    } else {
      expect(false, "\(method) 应该是失败")
    }
  }
}

/// 真的钥匙串：查询的各个键写错的话，这里会以 errSecParam 或者「明明写了却读不到」的
/// 形式暴露出来。service 带一个随机后缀，不和别的条目撞。
///
/// 无头的 CI 机器上可能没有登录钥匙串（写的时候回 errSecNoDefaultKeychain 或
/// errSecInteractionNotAllowed）：那是环境的事、不是代码的错，大声说明之后跳过。
func testCredentialKeychainRoundTrip() throws {
  let vault = KeychainCredentialVault(
    service: "com.yinxia.bridge-tests." + UUID().uuidString, accessible: nil)
  expect(try vault.read(account) == nil, "没有这一条时回 nil")
  do {
    try vault.write(account, value: "第一份")
  } catch let failure as CredentialFailure
    where failure.status == errSecNoDefaultKeychain || failure.status == errSecInteractionNotAllowed {
    print("  ！这台机器上没有可用的钥匙串（OSStatus \(failure.status)），真的钥匙串那几条没验。")
    return
  }
  try vault.write(account, value: "第一份")
  expectEqual(try vault.read(account), "第一份", "写进去的读回来")
  try vault.write(account, value: "第二份")
  expectEqual(try vault.read(account), "第二份", "再写一次是覆盖")
  try vault.delete(account)
  expect(try vault.read(account) == nil, "删掉之后读不到")
  try vault.delete(account)
  expect(true, "本来就没有，再删一次也不抛")
}
