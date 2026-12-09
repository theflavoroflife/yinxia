// app/ios 里不碰 UIKit 的那部分逻辑的用例入口（design.md §20.3 / §20.7 阶段 1）。
//
// 开发机是 Windows，这边的用例只在 CI 的 macOS 机器上跑：ios.yml 的 simulator 一档
// 用 swiftc 把 Runner 里只依赖 Foundation（和 Security）的几个文件——MediaState.swift、
// MusicImport.swift、CredentialStore.swift、StorageState.swift、WebAuthState.swift——和这个目录一起编成
// 一个命令行程序再执行（不用 xcodebuild test——那要等核心交叉编译完，晚十几分钟才
// 知道 Swift 写没写对）。所以这里不用 XCTest，自己数通过和失败。
//
// 这份文件只能有顶层代码（文件名必须是 main.swift）；用例写在同目录别的文件里。

import Foundation

var passed = 0
var failed = 0

func expect(_ condition: Bool, _ message: String, file: StaticString = #file, line: UInt = #line) {
  if condition {
    passed += 1
  } else {
    failed += 1
    print("  ✗ \(file):\(line) \(message)")
  }
}

func expectEqual<T: Equatable>(_ actual: T, _ expected: T, _ what: String,
                               file: StaticString = #file, line: UInt = #line) {
  expect(actual == expected, "\(what)：期望 \(expected)，实际 \(actual)", file: file, line: line)
}

func run(_ name: String, _ body: () throws -> Void) {
  do {
    try body()
    print("  ✓ \(name)")
  } catch {
    failed += 1
    print("  ✗ \(name) 抛出了错误：\(error)")
  }
}

// 用例名和正文对照着看：MediaStateTests.swift、MusicImportTests.swift、
// CredentialStoreTests.swift、StorageStateTests.swift、WebAuthStateTests.swift。
run("media 参数：正在播") { try testMediaStatePlaying() }
run("media 参数：暂停时速率是 0") { try testMediaStatePaused() }
run("media 参数：缺的键和类型不对的键") { try testMediaStateToleratesBadInput() }
run("打断：之前在播才接着播") { try testInterruptionPolicy() }
run("openUrl 白名单") { try testOpenUrlPolicy() }
run("导入：拷哪些文件") { try testImportDecisions() }
run("导入：目标文件夹叫什么") { try testImportFolderNames() }
run("导入：真的拷进 Documents/Music") { try testImportCopiesFiles() }
run("导入：重复导入和没有歌的文件夹") { try testImportIsRepeatable() }
run("凭证通道：参数和错误码") { try testCredentialArguments() }
run("凭证通道：钥匙串打不开") { try testCredentialKeychainFailure() }
run("凭证：真的钥匙串存取删") { try testCredentialKeychainRoundTrip() }
run("分享：收哪些文件") { try testShareRequest() }
run("计费网络：怎么判") { try testMeteredNetworkState() }
run("系统授权窗口：参数") { try testWebAuthRequest() }
run("系统授权窗口：怎么结束的") { try testWebAuthReply() }

print("swift bridge tests: \(passed) passed, \(failed) failed")
exit(failed == 0 ? 0 : 1)
