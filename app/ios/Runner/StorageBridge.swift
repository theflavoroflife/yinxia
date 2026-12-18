// 通道 `yinxia/storage` 的 iOS 一半（design.md §20.4 / §20.5 / §20.7 阶段 1、阶段 2），
// Android 那边是 StorageBridge.kt。Dart 侧的调用不改（lib/platform/android_storage.dart 的
// AndroidStorage）。四件事：
// · 「添加音乐文件夹」（阶段 1）：pickMusicFolder 先问 requestAudioPermission（iOS 上恒
//   true），再弹选择器。iOS 的沙盒不让 App 常驻读别的 App 的文件夹，所以这里不是
//   「登记一个路径」，而是：弹「文件」App 的文件夹选择器（UIDocumentPickerViewController）
//   → 用户选一个文件夹 → 把里面的歌复制进 App 的 Documents/Music/<文件夹名>/
//   （MusicImport.swift）→ 把那个目录回给 Dart 去登记成音乐库根。选择器给的读取权只在
//   这一回有效，复制完之前不能松。复制要一阵子，进度经 importProgress 事件回给 Dart
//   （那边弹一个进度框）。
// · 「导出日志」的系统分享面板（阶段 2）：shareFiles 弹 UIActivityViewController。
// · 「仅 Wi-Fi 下载」要问的计费网络（阶段 2）：isMeteredNetwork，NWPathMonitor。
// · exportToMusic 回 unsupported：下载目录本来就在「文件」App 里看得到，Dart 侧在 iOS
//   上不调它。

import AVFoundation
import Flutter
import Foundation
import Network
import UIKit
import UniformTypeIdentifiers

final class StorageBridge: NSObject, UIDocumentPickerDelegate {
  private static let channelName = "yinxia/storage"

  private let channel: FlutterMethodChannel
  /// 只允许同时开一个选择器；第二次调用回 busy（和 Android 一致）。
  private var pendingPick: FlutterResult?
  private var audioExtensions: Set<String> = []

  /// 「现在是不是计费网络」（§18.9）。NWPathMonitor 常驻：网络一变就在它自己的队列上
  /// 更新，主线程来问的时候 sync 过去取最近一次的。
  private let networkQueue = DispatchQueue(label: "yinxia.network")
  private let pathMonitor = NWPathMonitor()
  private var network = MeteredNetworkState()

  private init(channel: FlutterMethodChannel) {
    self.channel = channel
    super.init()
    pathMonitor.pathUpdateHandler = { [weak self] path in
      self?.network.update(isExpensive: path.isExpensive, isConstrained: path.isConstrained)
    }
    pathMonitor.start(queue: networkQueue)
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
    case "shareFiles":
      shareFiles(call.arguments, result: result)
    case "isMeteredNetwork":
      result(isMeteredNetwork())
    case "transcodeToAac":
      transcodeToAac(call.arguments, result: result)
    default:
      result(FlutterMethodNotImplemented)
    }
  }

  // MARK: - 分享面板（导出日志）

  private func shareFiles(_ arguments: Any?, result: @escaping FlutterResult) {
    let request: ShareRequest
    do {
      request = try ShareRequest.parse(
        arguments,
        allowedRoots: [Self.documentsDirectory(), FileManager.default.temporaryDirectory])
    } catch let failure as ShareRequest.Failure {
      result(FlutterError(code: failure.code, message: failure.message, details: nil))
      return
    } catch {
      result(FlutterError(code: "bad_args", message: "cannot share these files", details: nil))
      return
    }
    guard let presenter = Self.topViewController() else {
      result(FlutterError(code: "unavailable", message: "no window to show the share sheet", details: nil))
      return
    }
    let controller = UIActivityViewController(
      activityItems: request.urls, applicationActivities: nil)
    // iPad 上分享面板是 popover，必须给锚点，不然一弹就崩（iPhone 上这几行不起作用）。
    let popover = controller.popoverPresentationController
    popover?.sourceView = presenter.view
    popover?.sourceRect = CGRect(
      x: presenter.view.bounds.midX, y: presenter.view.bounds.midY, width: 1, height: 1)
    popover?.permittedArrowDirections = []
    // 回话放在面板关掉之后（Android 那边是弹出来就回）：Dart 那边等这一句再出提示，
    // 提示不会被面板盖住。面板没弹出来的话不会有这一句，Dart 那边只是不出提示。
    controller.completionWithItemsHandler = { _, _, _, _ in
      result(true)
    }
    presenter.present(controller, animated: true)
    // present 没成（比如正有别的控制器在出场）系统只打一行日志、不报错，上面那句回话
    // 也就永远不来：下一轮看面板有没有真的挂上去，没有就照「打不开」回话，别让 Dart
    // 那边一直等。
    DispatchQueue.main.async {
      guard controller.presentingViewController == nil else { return }
      controller.completionWithItemsHandler = nil
      result(FlutterError(code: "unavailable", message: "could not show the share sheet", details: nil))
    }
  }

  // MARK: - 计费网络（仅 Wi-Fi 下载）

  private func isMeteredNetwork() -> Bool {
    networkQueue.sync { self.network.isMetered }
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

  // MARK: - 系统级硬件音频转码（零安装包增重：AVAssetReader + AVAssetWriter → AAC .m4a）

  private func transcodeToAac(_ arguments: Any?, result: @escaping FlutterResult) {
    guard let map = arguments as? [String: Any],
      let inputPath = (map["input"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
      let outputPath = (map["output"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
      !inputPath.isEmpty, !outputPath.isEmpty
    else {
      result(FlutterError(code: "bad_args", message: "缺少 input 或 output 路径", details: nil))
      return
    }
    let bitrate = (map["bitrate"] as? Int) ?? 192_000
    let inputURL = URL(fileURLWithPath: inputPath)
    let outputURL = URL(fileURLWithPath: outputPath)

    DispatchQueue.global(qos: .utility).async {
      Self.runAacTranscode(inputURL: inputURL, outputURL: outputURL, bitrate: bitrate) { error in
        DispatchQueue.main.async {
          if let error = error {
            try? FileManager.default.removeItem(at: outputURL)
            result(FlutterError(code: "transcode_failed", message: error, details: nil))
          } else {
            result(true)
          }
        }
      }
    }
  }

  private static func runAacTranscode(
    inputURL: URL,
    outputURL: URL,
    bitrate: Int,
    completion: @escaping (String?) -> Void
  ) {
    let fm = FileManager.default
    guard fm.fileExists(atPath: inputURL.path) else {
      completion("输入音频文件不存在")
      return
    }
    do {
      try fm.createDirectory(
        at: outputURL.deletingLastPathComponent(),
        withIntermediateDirectories: true)
      if fm.fileExists(atPath: outputURL.path) {
        try fm.removeItem(at: outputURL)
      }
    } catch {
      completion("准备输出目录失败：\(error.localizedDescription)")
      return
    }

    let asset = AVURLAsset(url: inputURL)
    guard let audioTrack = asset.tracks(withMediaType: .audio).first else {
      completion("未在文件中找到音频轨")
      return
    }

    var srcRate: Double = 44_100
    var srcChannels: Int = 2
    if let desc = audioTrack.formatDescriptions.first {
      let cfDesc = desc as! CMAudioFormatDescription
      if let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(cfDesc)?.pointee {
        if asbd.mSampleRate > 0 { srcRate = asbd.mSampleRate }
        if asbd.mChannelsPerFrame > 0 { srcChannels = Int(asbd.mChannelsPerFrame) }
      }
    }
    let targetRate: Double
    if srcRate <= 48_000 {
      targetRate = srcRate
    } else if Int(srcRate.rounded()) % 44_100 == 0 {
      targetRate = 44_100
    } else {
      targetRate = 48_000
    }
    let targetChannels = min(max(srcChannels, 1), 2)

    let reader: AVAssetReader
    let writer: AVAssetWriter
    do {
      reader = try AVAssetReader(asset: asset)
      writer = try AVAssetWriter(outputURL: outputURL, fileType: .m4a)
    } catch {
      completion("初始化系统转码器失败：\(error.localizedDescription)")
      return
    }

    let readerSettings: [String: Any] = [
      AVFormatIDKey: kAudioFormatLinearPCM,
      AVSampleRateKey: targetRate,
      AVNumberOfChannelsKey: targetChannels,
      AVLinearPCMBitDepthKey: 16,
      AVLinearPCMIsBigEndianKey: false,
      AVLinearPCMIsFloatKey: false,
      AVLinearPCMIsNonInterleaved: false,
    ]
    let readerOutput = AVAssetReaderTrackOutput(track: audioTrack, outputSettings: readerSettings)
    readerOutput.alwaysCopiesSampleData = false
    guard reader.canAdd(readerOutput) else {
      completion("无法读取该音频格式")
      return
    }
    reader.add(readerOutput)

    let writerSettings: [String: Any] = [
      AVFormatIDKey: kAudioFormatMPEG4AAC,
      AVSampleRateKey: targetRate,
      AVNumberOfChannelsKey: targetChannels,
      AVEncoderBitRateKey: bitrate,
    ]
    let writerInput = AVAssetWriterInput(mediaType: .audio, outputSettings: writerSettings)
    writerInput.expectsMediaDataInRealTime = false
    guard writer.canAdd(writerInput) else {
      completion("无法配置 AAC 编码器")
      return
    }
    writer.add(writerInput)

    guard reader.startReading() else {
      completion(reader.error?.localizedDescription ?? "音频解码启动失败")
      return
    }
    guard writer.startWriting() else {
      reader.cancelReading()
      completion(writer.error?.localizedDescription ?? "AAC 编码启动失败")
      return
    }
    writer.startSession(atSourceTime: .zero)

    let pumpQueue = DispatchQueue(label: "yinxia.transcode.aac")
    var finished = false
    writerInput.requestMediaDataWhenReady(on: pumpQueue) {
      while writerInput.isReadyForMoreMediaData && !finished {
        if let sample = readerOutput.copyNextSampleBuffer() {
          if !writerInput.append(sample) {
            finished = true
            reader.cancelReading()
            writer.cancelWriting()
            completion(writer.error?.localizedDescription ?? "写入 AAC 数据失败")
            return
          }
        } else {
          finished = true
          writerInput.markAsFinished()
          if reader.status == .failed {
            writer.cancelWriting()
            completion(reader.error?.localizedDescription ?? "音频解码失败")
            return
          }
          writer.finishWriting {
            if writer.status == .completed {
              completion(nil)
            } else {
              completion(writer.error?.localizedDescription ?? "封装 .m4a 失败")
            }
          }
          return
        }
      }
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
