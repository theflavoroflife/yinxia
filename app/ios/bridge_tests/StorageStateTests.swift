// Runner/StorageState.swift 的用例（入口在 main.swift）：分享面板收哪些文件、「现在是不是
// 计费网络」怎么判。路径那几条用真的临时目录。

import Foundation

func testShareRequest() throws {
  let files = FileManager.default
  let root = files.temporaryDirectory
    .appendingPathComponent("yinxia-share-" + UUID().uuidString, isDirectory: true)
  try files.createDirectory(at: root, withIntermediateDirectories: true)
  defer { try? files.removeItem(at: root) }
  let documents = root.appendingPathComponent("Documents", isDirectory: true)
  let logs = documents.appendingPathComponent("Logs", isDirectory: true)
  try files.createDirectory(
    at: logs.appendingPathComponent("crash", isDirectory: true), withIntermediateDirectories: true)
  let log = logs.appendingPathComponent("yinxia.log")
  try "log".write(to: log, atomically: true, encoding: .utf8)
  let crash = logs.appendingPathComponent("crash/a.txt")
  try "crash".write(to: crash, atomically: true, encoding: .utf8)
  // 容器外面（不许交出去）的文件：和 Documents 并列。整个用例都在临时目录里，所以
  // 允许的根只给 Documents——把系统临时目录也算进去的话它就变成「里面」了。
  let outside = root.appendingPathComponent("secret.db")
  try "db".write(to: outside, atomically: true, encoding: .utf8)
  let roots = [documents]
  // parse 会把路径还原成真实位置（解开符号链接；macOS 上 /var 是 /private/var 的链接），
  // 比的时候期望值也还原一遍。
  func real(_ url: URL) -> URL { url.standardizedFileURL.resolvingSymlinksInPath() }

  func expectRejected(_ arguments: Any?, _ code: String, _ what: String) {
    do {
      _ = try ShareRequest.parse(arguments, allowedRoots: roots)
      expect(false, "\(what)：应该拒绝")
    } catch let failure as ShareRequest.Failure {
      expectEqual(failure.code, code, "\(what)的错误码")
    } catch {
      expect(false, "\(what)：抛的不是 ShareRequest.Failure（\(error)）")
    }
  }

  // 正常：路径收成文件 URL，标题原样。
  let ok = try ShareRequest.parse(
    ["paths": [log.path, crash.path], "title": "音匣日志"], allowedRoots: roots)
  expectEqual(ok.urls, [real(log), real(crash)], "收下的文件")
  expectEqual(ok.title, "音匣日志", "标题")
  let noTitle = try ShareRequest.parse(["paths": [log.path]], allowedRoots: roots)
  expectEqual(noTitle.title, "", "没给标题")

  // 用 .. 往外绕：按还原后的真实位置比。
  let sneaky = logs.appendingPathComponent("../secret.db").path
  expectRejected(["paths": [sneaky]], "bad_path", "用 .. 绕到容器外面")
  expectRejected(["paths": [outside.path]], "bad_path", "容器外面的文件")
  expectRejected(["paths": [logs.path]], "bad_path", "目录不是文件")
  expectRejected(["paths": [logs.appendingPathComponent("missing.txt").path]], "bad_path",
    "文件不存在")
  // 有一个不合格就整个拒绝，不交出去一半。
  expectRejected(["paths": [log.path, outside.path]], "bad_path", "混了一个外面的")

  expectRejected(["paths": []], "bad_args", "一个文件都没给")
  expectRejected(nil, "bad_args", "没有参数")
  expectRejected(["paths": [1, 2]], "bad_args", "路径都不是字符串")
}

func testMeteredNetworkState() throws {
  var state = MeteredNetworkState()
  expectEqual(state.isMetered, false, "还没收到过更新：当不计费")
  state.update(isExpensive: false, isConstrained: false)
  expectEqual(state.isMetered, false, "普通 Wi-Fi")
  state.update(isExpensive: true, isConstrained: false)
  expectEqual(state.isMetered, true, "移动数据 / 个人热点")
  state.update(isExpensive: false, isConstrained: true)
  expectEqual(state.isMetered, true, "开了低数据模式的 Wi-Fi")
  state.update(isExpensive: true, isConstrained: true)
  expectEqual(state.isMetered, true, "两个标志都在")
  state.update(isExpensive: false, isConstrained: false)
  expectEqual(state.isMetered, false, "回到普通 Wi-Fi 之后不再算")
}
