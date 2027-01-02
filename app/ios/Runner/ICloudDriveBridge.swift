// 通道 `yinxia/icloud_drive` 的 iOS 实现（方案 A2）：
// 不申请 iCloud Container entitlement，无需付费开发者账号；通过系统「文件」选择器
// 获取用户在 iCloud Drive 中选定目录的 Security-Scoped Bookmark 并持久化到 UserDefaults。
// - 列目录时识别未下载的 `.xxx.icloud` 占位文件，还原真实文件名；
// - 点播时通过 `startDownloadingUbiquitousItem` 按需拉取，并经 `NSFileCoordinator`
//   暂存到 Caches 目录供 Dart/MediaProxy 做完整 Range 读取；
// - 支持直接写入新文件（音频 / 歌词），由 iOS 自动后台同步到用户的 iCloud 2T。
// - 不执行远程删除操作。

import Flutter
import Foundation
import UIKit
import UniformTypeIdentifiers

final class ICloudDriveBridge: NSObject, UIDocumentPickerDelegate {
  private static let channelName = "yinxia/icloud_drive"
  private static let bookmarkPrefix = "yinxia.icloud.bookmark."
  private static let namePrefix = "yinxia.icloud.name."

  private let channel: FlutterMethodChannel
  private var pendingPick: FlutterResult?
  private let workQueue = DispatchQueue(label: "yinxia.icloud.work", qos: .userInitiated)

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

  static func register(messenger: FlutterBinaryMessenger) -> ICloudDriveBridge {
    ICloudDriveBridge(channel: FlutterMethodChannel(name: channelName, binaryMessenger: messenger))
  }

  private func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    let args = call.arguments as? [String: Any] ?? [:]
    switch call.method {
    case "pickFolder":
      pickFolder(result: result)
    case "list":
      guard let accountId = args["accountId"] as? String, !accountId.isEmpty else {
        result(FlutterError(code: "bad_args", message: "missing accountId", details: nil))
        return
      }
      let dir = (args["dir"] as? String) ?? ""
      workQueue.async {
        self.listEntries(accountId: accountId, dir: dir, result: result)
      }
    case "stat":
      guard let accountId = args["accountId"] as? String, !accountId.isEmpty,
            let path = args["path"] as? String else {
        result(FlutterError(code: "bad_args", message: "missing accountId or path", details: nil))
        return
      }
      workQueue.async {
        self.statEntry(accountId: accountId, path: path, result: result)
      }
    case "ensureLocal":
      guard let accountId = args["accountId"] as? String, !accountId.isEmpty,
            let path = args["path"] as? String, !path.isEmpty else {
        result(FlutterError(code: "bad_args", message: "missing accountId or path", details: nil))
        return
      }
      workQueue.async {
        self.ensureLocalCopy(accountId: accountId, path: path, result: result)
      }
    case "writeFile":
      guard let accountId = args["accountId"] as? String, !accountId.isEmpty,
            let path = args["path"] as? String, !path.isEmpty,
            let data = args["data"] as? FlutterStandardTypedData else {
        result(FlutterError(code: "bad_args", message: "missing accountId, path, or data", details: nil))
        return
      }
      workQueue.async {
        self.writeFile(accountId: accountId, path: path, data: data.data, result: result)
      }
    case "mkdirs":
      guard let accountId = args["accountId"] as? String, !accountId.isEmpty,
            let dir = args["dir"] as? String else {
        result(FlutterError(code: "bad_args", message: "missing accountId or dir", details: nil))
        return
      }
      workQueue.async {
        self.mkdirs(accountId: accountId, dir: dir, result: result)
      }
    case "removeBookmark":
      guard let accountId = args["accountId"] as? String, !accountId.isEmpty else {
        result(FlutterError(code: "bad_args", message: "missing accountId", details: nil))
        return
      }
      let defaults = UserDefaults.standard
      defaults.removeObject(forKey: Self.bookmarkPrefix + accountId)
      defaults.removeObject(forKey: Self.namePrefix + accountId)
      if let cachesRoot = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?
        .appendingPathComponent("yinxia-icloud", isDirectory: true)
        .appendingPathComponent(accountId, isDirectory: true) {
        try? FileManager.default.removeItem(at: cachesRoot)
      }
      result(true)
    default:
      result(FlutterMethodNotImplemented)
    }
  }

  // MARK: - 文件夹选择器与书签

  private func pickFolder(result: @escaping FlutterResult) {
    guard pendingPick == nil else {
      result(FlutterError(code: "busy", message: "folder picker already open", details: nil))
      return
    }
    guard let presenter = Self.topViewController() else {
      result(FlutterError(code: "unavailable", message: "no view controller available", details: nil))
      return
    }
    pendingPick = result
    let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.folder])
    picker.delegate = self
    picker.allowsMultipleSelection = false
    presenter.present(picker, animated: true)
  }

  func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
    guard let result = pendingPick else { return }
    pendingPick = nil
    guard let url = urls.first else {
      result(nil)
      return
    }
    let accessed = url.startAccessingSecurityScopedResource()
    defer {
      if accessed { url.stopAccessingSecurityScopedResource() }
    }
    do {
      // iOS 上不传 .withSecurityScope（那是 macOS 专属选项）。
      let data = try url.bookmarkData(
        options: [],
        includingResourceValuesForKeys: nil,
        relativeTo: nil
      )
      let id = UUID().uuidString.lowercased()
      let name = url.lastPathComponent.isEmpty ? "iCloud Drive" : url.lastPathComponent
      let defaults = UserDefaults.standard
      defaults.set(data, forKey: Self.bookmarkPrefix + id)
      defaults.set(name, forKey: Self.namePrefix + id)
      result([
        "id": id,
        "name": name,
      ])
    } catch {
      result(FlutterError(
        code: "bookmark_failed",
        message: "保存目录授权书签失败：\(error.localizedDescription)",
        details: nil
      ))
    }
  }

  func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
    guard let result = pendingPick else { return }
    pendingPick = nil
    result(nil)
  }

  // MARK: - 书签解析

  private func resolveRootURL(accountId: String) throws -> URL {
    let defaults = UserDefaults.standard
    guard let data = defaults.data(forKey: Self.bookmarkPrefix + accountId) else {
      throw NSError(
        domain: "yinxia.icloud",
        code: 401,
        userInfo: [NSLocalizedDescriptionKey: "未找到 iCloud 文件夹授权，请重新选择目录"]
      )
    }
    var isStale = false
    let url = try URL(
      resolvingBookmarkData: data,
      options: [],
      relativeTo: nil,
      bookmarkDataIsStale: &isStale
    )
    if isStale {
      let accessed = url.startAccessingSecurityScopedResource()
      defer {
        if accessed { url.stopAccessingSecurityScopedResource() }
      }
      if let refreshed = try? url.bookmarkData(
        options: [],
        includingResourceValuesForKeys: nil,
        relativeTo: nil
      ) {
        defaults.set(refreshed, forKey: Self.bookmarkPrefix + accountId)
      }
    }
    return url
  }

  private static func childURL(root: URL, relative: String) -> URL {
    let cleaned = relative
      .split(separator: "/")
      .map(String.init)
      .filter { !$0.isEmpty && $0 != "." && $0 != ".." }
    var target = root
    for seg in cleaned {
      target = target.appendingPathComponent(seg)
    }
    return target
  }

  /// 将 `.歌曲.flac.icloud` 占位文件名还原为 `歌曲.flac`。
  private static func unwrapPlaceholderName(_ name: String) -> (realName: String, isPlaceholder: Bool) {
    if name.hasPrefix(".") && name.hasSuffix(".icloud") && name.count > 8 {
      let start = name.index(after: name.startIndex)
      let end = name.index(name.endIndex, offsetBy: -7)
      let inner = String(name[start..<end])
      if !inner.isEmpty {
        return (inner, true)
      }
    }
    return (name, false)
  }

  private static func joinedRelative(_ dir: String, _ name: String) -> String {
    let trimmed = dir.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    return trimmed.isEmpty ? name : "\(trimmed)/\(name)"
  }

  // MARK: - 列目录与元数据

  private func listEntries(accountId: String, dir: String, result: @escaping FlutterResult) {
    do {
      let root = try resolveRootURL(accountId: accountId)
      let accessed = root.startAccessingSecurityScopedResource()
      defer {
        if accessed { root.stopAccessingSecurityScopedResource() }
      }
      let targetDir = Self.childURL(root: root, relative: dir)
      let fm = FileManager.default
      let keys: Set<URLResourceKey> = [
        .isDirectoryKey,
        .fileSizeKey,
        .contentModificationDateKey,
        .ubiquitousItemDownloadingStatusKey,
      ]
      let urls = try fm.contentsOfDirectory(
        at: targetDir,
        includingPropertiesForKeys: Array(keys),
        options: []
      )
      var items: [[String: Any]] = []
      var seen = Set<String>()
      for url in urls {
        let rawName = url.lastPathComponent
        if rawName == "__MACOSX" { continue }
        let (realName, isPlaceholder) = Self.unwrapPlaceholderName(rawName)
        if !isPlaceholder && realName.hasPrefix(".") { continue }
        if !seen.insert(realName).inserted { continue }

        let values = try? url.resourceValues(forKeys: keys)
        let isDir = isPlaceholder ? false : (values?.isDirectory ?? false)
        let size = values?.fileSize ?? 0
        let mtimeSec = Int64(values?.contentModificationDate?.timeIntervalSince1970 ?? 0)
        let relPath = Self.joinedRelative(dir, realName)
        items.append([
          "path": relPath,
          "name": realName,
          "size": isPlaceholder ? 0 : size,
          "mtimeSec": mtimeSec,
          "isDir": isDir,
          "isPlaceholder": isPlaceholder,
        ])
      }
      DispatchQueue.main.async {
        result(items)
      }
    } catch {
      DispatchQueue.main.async {
        result(FlutterError(
          code: "list_failed",
          message: "读取 iCloud 目录失败：\(error.localizedDescription)",
          details: nil
        ))
      }
    }
  }

  private func statEntry(accountId: String, path: String, result: @escaping FlutterResult) {
    do {
      let root = try resolveRootURL(accountId: accountId)
      let accessed = root.startAccessingSecurityScopedResource()
      defer {
        if accessed { root.stopAccessingSecurityScopedResource() }
      }
      let fm = FileManager.default
      let direct = Self.childURL(root: root, relative: path)
      let parent = direct.deletingLastPathComponent()
      let baseName = direct.lastPathComponent
      let placeholder = parent.appendingPathComponent(".\(baseName).icloud")
      let target: URL
      let isPlaceholder: Bool
      if fm.fileExists(atPath: direct.path) {
        target = direct
        isPlaceholder = false
      } else if fm.fileExists(atPath: placeholder.path) {
        target = placeholder
        isPlaceholder = true
      } else {
        DispatchQueue.main.async { result(nil) }
        return
      }
      let keys: Set<URLResourceKey> = [
        .isDirectoryKey,
        .fileSizeKey,
        .contentModificationDateKey,
      ]
      let values = try? target.resourceValues(forKeys: keys)
      let isDir = isPlaceholder ? false : (values?.isDirectory ?? false)
      let size = isPlaceholder ? 0 : (values?.fileSize ?? 0)
      let mtimeSec = Int64(values?.contentModificationDate?.timeIntervalSince1970 ?? 0)
      DispatchQueue.main.async {
        result([
          "path": path.trimmingCharacters(in: CharacterSet(charactersIn: "/")),
          "name": baseName,
          "size": size,
          "mtimeSec": mtimeSec,
          "isDir": isDir,
          "isPlaceholder": isPlaceholder,
        ])
      }
    } catch {
      DispatchQueue.main.async {
        result(FlutterError(
          code: "stat_failed",
          message: "读取 iCloud 文件信息失败：\(error.localizedDescription)",
          details: nil
        ))
      }
    }
  }

  // MARK: - 按需下载并暂存到本地缓存

  private func ensureLocalCopy(accountId: String, path: String, result: @escaping FlutterResult) {
    do {
      let root = try resolveRootURL(accountId: accountId)
      let accessed = root.startAccessingSecurityScopedResource()
      defer {
        if accessed { root.stopAccessingSecurityScopedResource() }
      }
      let fm = FileManager.default
      let direct = Self.childURL(root: root, relative: path)
      let placeholder = direct.deletingLastPathComponent()
        .appendingPathComponent(".\(direct.lastPathComponent).icloud")

      // 尚未从 iCloud 拉取到本地时触发系统按需下载并轮询等待就绪。
      let downloadTarget = fm.fileExists(atPath: direct.path) ? direct : placeholder
      if !fm.fileExists(atPath: downloadTarget.path) {
        DispatchQueue.main.async {
          result(FlutterError(code: "not_found", message: "iCloud 文件不存在", details: nil))
        }
        return
      }
      let isUbiquitous = (try? downloadTarget.resourceValues(forKeys: [.isUbiquitousItemKey]))?.isUbiquitousItem ?? false
      if isUbiquitous || !fm.fileExists(atPath: direct.path) {
        try? fm.startDownloadingUbiquitousItem(at: downloadTarget)
        let deadline = Date().addingTimeInterval(60)
        while Date() < deadline {
          if fm.fileExists(atPath: direct.path) {
            let status = (try? direct.resourceValues(forKeys: [.ubiquitousItemDownloadingStatusKey]))?
              .ubiquitousItemDownloadingStatus
            if status == nil || status == .current {
              break
            }
          }
          Thread.sleep(forTimeInterval: 0.25)
        }
      }

      guard fm.fileExists(atPath: direct.path) else {
        DispatchQueue.main.async {
          result(FlutterError(code: "timeout", message: "等待 iCloud 下载超时，请稍后重试", details: nil))
        }
        return
      }

      // 通过 NSFileCoordinator 复制到 Caches/<accountId>/，确保 Dart 脱离安全作用域后仍可自由 Range 读取，
      // 并在移除该 iCloud 账号时可一键清理本机暂存副本。
      let cachesRoot = fm.urls(for: .cachesDirectory, in: .userDomainMask).first!
        .appendingPathComponent("yinxia-icloud", isDirectory: true)
        .appendingPathComponent(accountId, isDirectory: true)
      try fm.createDirectory(at: cachesRoot, withIntermediateDirectories: true)
      let safeKey = Data(path.utf8).base64EncodedString()
        .replacingOccurrences(of: "/", with: "_")
        .replacingOccurrences(of: "+", with: "-")
        .replacingOccurrences(of: "=", with: "")
      let ext = direct.pathExtension
      let staged = cachesRoot.appendingPathComponent(ext.isEmpty ? safeKey : "\(safeKey).\(ext)")

      let srcAttrs = try fm.attributesOfItem(atPath: direct.path)
      let srcSize = (srcAttrs[.size] as? NSNumber)?.int64Value ?? 0
      let srcMtime = (srcAttrs[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0

      if fm.fileExists(atPath: staged.path),
         let dstAttrs = try? fm.attributesOfItem(atPath: staged.path),
         let dstSize = (dstAttrs[.size] as? NSNumber)?.int64Value,
         let dstMtime = (dstAttrs[.modificationDate] as? Date)?.timeIntervalSince1970,
         dstSize == srcSize,
         abs(dstMtime - srcMtime) < 1 {
        DispatchQueue.main.async { result(staged.path) }
        return
      }

      var coordErr: NSError?
      var copyErr: Error?
      let coordinator = NSFileCoordinator(filePresenter: nil)
      coordinator.coordinate(readingItemAt: direct, options: [], error: &coordErr) { readableURL in
        do {
          if fm.fileExists(atPath: staged.path) {
            try fm.removeItem(at: staged)
          }
          try fm.copyItem(at: readableURL, to: staged)
        } catch {
          copyErr = error
        }
      }
      if let err = copyErr ?? coordErr {
        throw err
      }
      DispatchQueue.main.async {
        result(staged.path)
      }
    } catch {
      DispatchQueue.main.async {
        result(FlutterError(
          code: "download_failed",
          message: "拉取 iCloud 文件失败：\(error.localizedDescription)",
          details: nil
        ))
      }
    }
  }

  // MARK: - 写入（下载直接保存到 iCloud Drive）

  private func writeFile(accountId: String, path: String, data: Data, result: @escaping FlutterResult) {
    do {
      let root = try resolveRootURL(accountId: accountId)
      let accessed = root.startAccessingSecurityScopedResource()
      defer {
        if accessed { root.stopAccessingSecurityScopedResource() }
      }
      let fm = FileManager.default
      let target = Self.childURL(root: root, relative: path)
      try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)

      var coordErr: NSError?
      var writeErr: Error?
      let coordinator = NSFileCoordinator(filePresenter: nil)
      coordinator.coordinate(writingItemAt: target, options: .forReplacing, error: &coordErr) { writableURL in
        do {
          try data.write(to: writableURL, options: .atomic)
        } catch {
          writeErr = error
        }
      }
      if let err = writeErr ?? coordErr {
        throw err
      }
      DispatchQueue.main.async {
        result(true)
      }
    } catch {
      DispatchQueue.main.async {
        result(FlutterError(
          code: "write_failed",
          message: "写入 iCloud Drive 失败：\(error.localizedDescription)",
          details: nil
        ))
      }
    }
  }

  private func mkdirs(accountId: String, dir: String, result: @escaping FlutterResult) {
    do {
      let root = try resolveRootURL(accountId: accountId)
      let accessed = root.startAccessingSecurityScopedResource()
      defer {
        if accessed { root.stopAccessingSecurityScopedResource() }
      }
      let target = Self.childURL(root: root, relative: dir)
      try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
      DispatchQueue.main.async {
        result(true)
      }
    } catch {
      DispatchQueue.main.async {
        result(FlutterError(
          code: "mkdir_failed",
          message: "创建 iCloud 目录失败：\(error.localizedDescription)",
          details: nil
        ))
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
