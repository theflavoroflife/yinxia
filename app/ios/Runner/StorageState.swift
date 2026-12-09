// 通道 yinxia/storage 里不碰 UIKit / Flutter 的那一半（design.md §20.4 / §20.7 阶段 2）：
// 分享面板要发的文件怎么从参数里取、哪些路径才允许交出去，以及「现在是不是计费网络」
// 怎么判。参数的形状见 lib/platform/android_storage.dart 的文件头，错误码和 Android 的
// StorageBridge.kt 对齐。
//
// 这个文件只 import Foundation——理由同 MediaState.swift（在 macOS 上用 swiftc 单独编出来
// 跑用例，app/ios/bridge_tests）。真正碰系统的两半在 StorageBridge.swift：
// UIActivityViewController 和 NWPathMonitor。

import Foundation

/// shareFiles 的一次请求：Dart 传 {paths: [String], title: String}（导出日志）。
struct ShareRequest: Equatable {
  var urls: [URL]
  var title: String

  enum Failure: Error {
    /// 一个文件都没给。
    case noFiles
    /// 不在允许的目录里，或者不是普通文件。
    case badPath(String)

    /// 和 Android 的 StorageBridge.kt 同两个错误码。
    var code: String {
      switch self {
      case .noFiles: return "bad_args"
      case .badPath: return "bad_path"
      }
    }

    var message: String {
      switch self {
      case .noFiles: return "no files to share"
      case .badPath(let path): return "not allowed to share: \(path)"
      }
    }
  }

  /// [allowedRoots] 是可以交出去的几个目录（App 的 Documents 和临时目录）。分享面板交出去
  /// 的文件别的 App 读得到，所以只放调用方点名的那几个目录下的文件——曲库数据库、配置
  /// 这些不会因为传错一个路径被带出去。路径先还原成真实位置再比（去掉 `..`、解开
  /// 符号链接；iOS 上 /var 实际是 /private/var）。
  static func parse(_ arguments: Any?, allowedRoots: [URL]) throws -> ShareRequest {
    let map = arguments as? [String: Any]
    let paths = (map?["paths"] as? [Any])?.compactMap { $0 as? String } ?? []
    guard !paths.isEmpty else { throw Failure.noFiles }
    let roots = allowedRoots.map { $0.standardizedFileURL.resolvingSymlinksInPath().path }
    var urls: [URL] = []
    for path in paths {
      let url = URL(fileURLWithPath: path).standardizedFileURL.resolvingSymlinksInPath()
      let contained = roots.contains { root in
        let prefix = root.hasSuffix("/") ? root : root + "/"
        return url.path == root || url.path.hasPrefix(prefix)
      }
      var isDirectory: ObjCBool = false
      guard contained,
        FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory),
        !isDirectory.boolValue
      else {
        throw Failure.badPath(path)
      }
      urls.append(url)
    }
    return ShareRequest(urls: urls, title: (map?["title"] as? String) ?? "")
  }
}

/// 「现在是不是计费网络」（§18.9 仅 Wi-Fi 下载）。NWPathMonitor 每次网络变化回调一次，
/// 把 path 上的两个标志记下来；来问的时候取最近一次的。
struct MeteredNetworkState: Equatable {
  private var expensive = false
  private var constrained = false

  mutating func update(isExpensive: Bool, isConstrained: Bool) {
    expensive = isExpensive
    constrained = isConstrained
  }

  /// 移动数据和个人热点（`isExpensive`）算，开了「低数据模式」的网络（`isConstrained`）
  /// 也算——用户开了低数据模式，就是不想让 App 悄悄下大文件。这比 Android 的
  /// `isActiveNetworkMetered` 多算了「Wi-Fi + 低数据模式」这一种（design.md §13.1）。
  /// 还没收到过更新时当不计费：拦错了比漏拦更烦人，真在计费网络上的话下一个下载
  /// 动作就被拦了。
  var isMetered: Bool { expensive || constrained }
}
