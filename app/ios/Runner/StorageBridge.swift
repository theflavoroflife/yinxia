// 「添加音乐文件夹」在 iOS 上的实现（design.md §20.4 / §20.5 / §20.7 阶段 1）：通道
// `yinxia/storage` 的 iOS 一半，Android 那边是 StorageBridge.kt。Dart 侧的调用不改
// （lib/platform/android_storage.dart 的 AndroidStorage）：pickMusicFolder 先问
// requestAudioPermission（iOS 上恒 true），再弹选择器。
//
// iOS 的沙盒不让 App 常驻读别的 App 的文件夹，所以这里不是「登记一个路径」，而是：
// 弹「文件」App 的文件夹选择器（UIDocumentPickerViewController）→ 用户选一个文件夹 →
// 把里面的歌复制进 App 的 Documents/Music/<文件夹名>/（MusicImport.swift）→ 把那个
// 目录回给 Dart 去登记成音乐库根。选择器给的读取权只在这一回有效，复制完之前不能松。
// 复制要一阵子，进度经 importProgress 事件回给 Dart（那边弹一个进度框）。

import Flutter
import Foundation
import UIKit
import UniformTypeIdentifiers

final class StorageBridge: NSObject, UIDocumentPickerDelegate {
  private static let channelName = "yinxia/storage"

  private let channel: FlutterMethodChannel
  /// 只允许同时开一个选择器；第二次调用回 busy（和 Android 一致）。
  private var pendingPick: FlutterResult?
  private var audioExtensions: Set<String> = []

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

  static func register(messenger: FlutterBinaryMessenger) -> StorageBridge {
    StorageBridge(channel: FlutterMethodChannel(name: channelName, binaryMessenger: messenger))
  }

  private func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    switch call.method {
    case "requestAudioPermission", "requestExportPermission":
      // iOS 没有「读取音频」这类运行时权限：用户在「文件」App 里选了哪个文件夹，哪个
      // 就读得到。Dart 侧（AndroidStorage.pickMusicFolder）会先问这一句。
      result(true)
    case "pickMusicFolder":
      pickMusicFolder(call.arguments, result: result)
    case "exportToMusic":
      // 下载目录本身就在「文件」App 的音匣文件夹里（Info.plist 的 UIFileSharingEnabled），
      // 不需要再导出一遍，Dart 侧在 iOS 上不调这个。真调到了说明哪边漏改了。
      result(FlutterError(code: "unsupported", message: "iOS 上不需要导出", details: nil))
    case "shareFiles", "isMeteredNetwork":
      // 阶段 2 再做（design.md §20.1）。
      result(FlutterMethodNotImplemented)
    default:
      result(FlutterMethodNotImplemented)
    }
  }

  // MARK: - 选文件夹

  private func pickMusicFolder(_ arguments: Any?, result: @escaping FlutterResult) {
    if pendingPick != nil {
      result(FlutterError(code: "busy", message: "folder picker already open", details: nil))
      return
    }
    // Dart 传 {extensions: [扩展名…]}（library.scan.extensions）；不传就按空集算，只会拷
    // 歌词和封面——所以 Dart 侧一定要传。
    if let list = (arguments as? [String: Any])?["extensions"] as? [String] {
      audioExtensions = Set(list.map { $0.lowercased() })
    }
    guard let presenter = Self.topViewController() else {
      result(FlutterError(code: "unavailable", message: "no window to show the folder picker", details: nil))
      return
    }
    pendingPick = result
    let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.folder], asCopy: false)
    picker.delegate = self
    picker.allowsMultipleSelection = false
    presenter.present(picker, animated: true)
  }

  func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
    guard let result = pendingPick else { return }
    pendingPick = nil
    guard let source = urls.first else {
      result(nil)
      return
    }
    startImport(from: source, extensions: audioExtensions, result: result)
  }

  func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
    let result = pendingPick
    pendingPick = nil
    result?(nil)
  }

  private func startImport(from source: URL, extensions: Set<String>, result: @escaping FlutterResult) {
    // 选到的文件夹在沙盒外：读取机会只在这一回，复制完之前不能松手。
    let accessing = source.startAccessingSecurityScopedResource()
    // 几百首无损要拷一阵：申请一段后台时间，用户中途切走也尽量拷完。
    let backgroundTask = UIApplication.shared.beginBackgroundTask(
      withName: "MusicImport", expirationHandler: nil)
    DispatchQueue.global(qos: .userInitiated).async {
      let outcome: Result<MusicImportResult, Error> = Result {
        try MusicImport.importFolder(
          at: source, into: Self.documentsDirectory(), audioExtensions: extensions
        ) { done, total in
          DispatchQueue.main.async { [weak self] in
            let progress: [String: Any] = ["done": done, "total": total]
            self?.channel.invokeMethod("importProgress", arguments: progress)
          }
        }
      }
      if accessing {
        source.stopAccessingSecurityScopedResource()
      }
      DispatchQueue.main.async { [weak self] in
        if backgroundTask != .invalid {
          UIApplication.shared.endBackgroundTask(backgroundTask)
        }
        self?.finishImport(outcome, result: result)
      }
    }
  }

  private func finishImport(_ outcome: Result<MusicImportResult, Error>, result: FlutterResult) {
    switch outcome {
    case .success(let imported):
      let reply: [String: Any] = [
        "uri": imported.source.absoluteString,
        "path": imported.folder.path,
        "copied": imported.copied,
        "skipped": imported.skipped,
        "failed": imported.failed,
        "encrypted": imported.encrypted,
        "total": imported.audioFound,
      ]
      result(reply)
    case .failure(let error):
      NSLog("yinxia: 导入音乐文件夹失败：\(error.localizedDescription)")
      result(FlutterError(code: "import_failed", message: error.localizedDescription, details: nil))
    }
  }

  /// 导入的落脚点：Documents/Music/<文件夹名>。Documents 和「文件」App 的
  /// 「我的 iPhone → 音匣」是同一个目录（Info.plist 的 UIFileSharingEnabled +
  /// LSSupportsOpeningDocumentsInPlace）。
  private static func documentsDirectory() -> URL {
    (try? FileManager.default.url(
      for: .documentDirectory, in: .userDomainMask, appropriateFor: nil, create: true))
      ?? FileManager.default.temporaryDirectory
  }

  /// 用来弹选择器的控制器：key window 的最上层。
  private static func topViewController() -> UIViewController? {
    let windows = UIApplication.shared.connectedScenes
      .compactMap { $0 as? UIWindowScene }
      .flatMap { $0.windows }
    let window = windows.first(where: { $0.isKeyWindow }) ?? windows.first
    var top = window?.rootViewController
    while let presented = top?.presentedViewController {
      top = presented
    }
    return top
  }
}
