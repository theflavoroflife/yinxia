// 「从『文件』App 导入音乐」里不碰 UIKit 的那一半（design.md §20.4 / §20.5 / §20.7
// 阶段 1）：判断每个文件拷不拷、目标文件夹叫什么、真的拷过去。
//
// iOS 的沙盒不让 App 读别的 App 的文件夹，也没有 Android 那种「读整个存储」的权限，
// 所以「添加音乐文件夹」在 iOS 上只能是：用户在「文件」App 里选一个文件夹，把里面的
// 歌**复制**进 App 自己的 Documents/Music/<文件夹名>/，再把那个目录登记成音乐库根。
// 复制不是移动——用户在「文件」里选的那份不动，两份互不影响（移除音乐目录时删的是
// App 里的这一份，design.md §13.1）。
//
// 这个文件只 import Foundation：能在 macOS 上用 swiftc 单独编出来跑用例
// （app/ios/bridge_tests）。碰 UIDocumentPicker 的那一半在 StorageBridge.swift。

import Foundation

/// 一个文件在导入时的去向。
enum ImportDecision: Equatable {
  /// 复制进 App：音频、歌词（.lrc）、许可 sidecar、文件夹封面。
  case copy
  /// 加密文件（.ncm / .qmc* / .mflac* / .mgg*）：导入不了，数出来好给用户一句话。
  case encrypted
  /// 别的（不是封面的图片、文档、视频……）：不拷，也不数。
  case skip
}

/// 一次导入的账，回给 Dart（AndroidStorage.pickMusicFolder 的返回值）。
struct MusicImportResult: Equatable {
  /// 用户在「文件」App 里选的文件夹。
  var source: URL
  /// App 里的目标目录（Documents/Music/<文件夹名>）。
  var folder: URL
  /// 源文件夹里一共多少首（按扩展名数，含之前已经拷进 App 的）。
  var audioFound = 0
  /// 这次新拷进来的曲目数（不含歌词、封面）。
  var copied = 0
  /// App 里已经有同名同大小的了、没拷的曲目数。
  var skipped = 0
  /// 拷失败的文件数（含歌词、封面）。
  var failed = 0
  /// 加密文件的个数。
  var encrypted = 0
}

enum MusicImport {
  /// 许可 sidecar 的固定后缀（download_manager.cpp 写的就是这个形状）。
  static let licenseSuffix = ".license.json"

  /// 歌词。核心扫描时按「同名 .lrc」找，所以跟着歌一起拷。
  static let sidecarExtensions: Set<String> = ["lrc"]

  /// 文件夹封面（和 core/src/scan/walker 同一张名单）。
  static let coverBaseNames: Set<String> = ["cover", "folder", "album"]
  static let coverExtensions: Set<String> = ["jpg", "jpeg", "png", "webp"]

  /// 下载目录占用的名字（Documents/Music/Yinxia，main.dart 的 defaultDownloadDir）。
  static let reservedFolderNames: Set<String> = ["yinxia"]

  static let fallbackFolderName = "音乐"

  /// `a.b.MP3` →（基名 `a.b`、扩展名 `mp3`）；没有点的 →（原名, ""）。
  static func splitName(_ name: String) -> (base: String, ext: String) {
    let nsName = name as NSString
    let ext = nsName.pathExtension.lowercased()
    return (ext.isEmpty ? name : nsName.deletingPathExtension, ext)
  }

  /// 这个文件拷不拷。音频扩展名由 Dart 传（library.scan.extensions），这里只认名字。
  static func decision(forFileName name: String, audioExtensions: Set<String>) -> ImportDecision {
    let parts = splitName(name)
    if audioExtensions.contains(parts.ext) { return .copy }
    // 许可 sidecar：`<完整文件名>.license.json`，和歌同一个名字。
    if name.lowercased().hasSuffix(licenseSuffix) { return .copy }
    if sidecarExtensions.contains(parts.ext) { return .copy }
    if coverBaseNames.contains(parts.base.lowercased()) && coverExtensions.contains(parts.ext) {
      return .copy
    }
    if isEncrypted(parts.ext) { return .encrypted }
    return .skip
  }

  /// 和核心的 scan::isEncryptedExtension 同一张名单。
  static func isEncrypted(_ ext: String) -> Bool {
    if ext == "ncm" { return true }
    return ext.hasPrefix("qmc") || ext.hasPrefix("mflac") || ext.hasPrefix("mgg")
  }

  /// App 里的目标文件夹叫什么：照搬用户选的那个名字，不能当目录名的字符换掉；和
  /// 下载目录重名（Yinxia）的加后缀——两个合成一个的话，下载的歌会被当成这个文件夹
  /// 里的（design.md §13.1）。
  static func destinationFolderName(for sourceName: String) -> String {
    var name = sourceName
    // iOS 的文件名里不会有 '/'，但分隔符 ':' 在「文件」App 里显示成 '/'；都换掉。
    for forbidden in ["/", ":"] {
      name = name.replacingOccurrences(of: forbidden, with: "-")
    }
    name = name.trimmingCharacters(in: .whitespacesAndNewlines)
    if name.isEmpty { name = fallbackFolderName }
    if reservedFolderNames.contains(name.lowercased()) {
      name += "（导入）"
    }
    return name
  }

  /// 把 [source] 里的歌拷进 `<documents>/Music/<文件夹名>/`，保留子目录结构。
  ///
  /// 隐藏文件（`.` 开头）和 `__MACOSX` 不拷——核心扫描时本来也跳过它们。App 里已有
  /// 同名同大小的文件算「已导入」，不重拷（重复导入同一个文件夹不会多出副本）。
  /// [progress] 每拷完一个文件调一次（done, total），在调用它的那条线程上。
  /// 读不到源文件夹时抛异常；单个文件拷失败只记账。
  static func importFolder(
    at source: URL,
    into documents: URL,
    audioExtensions: Set<String>,
    progress: ((Int, Int) -> Void)? = nil
  ) throws -> MusicImportResult {
    let folderName = destinationFolderName(for: source.lastPathComponent)
    let destination = documents
      .appendingPathComponent("Music", isDirectory: true)
      .appendingPathComponent(folderName, isDirectory: true)
    var result = MusicImportResult(source: source, folder: destination)

    // 先数一遍要拷什么，进度条才有总数。
    var plan: [(relative: String, url: URL)] = []
    var pending: [(url: URL, prefix: String, depth: Int)] = [(source, "", 0)]
    while let (directory, prefix, depth) = pending.popLast() {
      let children: [URL]
      // 最外一层读不到就整个失败；里层的读不到当空目录（少见，不值得让整次导入白做）。
      if depth == 0 {
        children = try listDirectory(directory)
      } else {
        children = (try? listDirectory(directory)) ?? []
      }
      for child in children {
        let name = child.lastPathComponent
        if name.hasPrefix(".") { continue }
        let values = try? child.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        // 符号链接不跟：文件提供器（网盘）给的链接可能指到外面，也可能绕回来。
        if values?.isSymbolicLink == true { continue }
        if values?.isDirectory == true {
          if depth < 32 && name.lowercased() != "__macosx" {
            pending.append((child, prefix + name + "/", depth + 1))
          }
          continue
        }
        let relative = prefix + name
        if audioExtensions.contains(splitName(name).ext) { result.audioFound += 1 }
        switch decision(forFileName: name, audioExtensions: audioExtensions) {
        case .copy: plan.append((relative, child))
        case .encrypted: result.encrypted += 1
        case .skip: break
        }
      }
    }

    // NSFileCoordinator 在用它的那条线程上建。
    let coordinator = NSFileCoordinator()
    var done = 0
    progress?(done, plan.count)
    for (relative, url) in plan {
      let isAudio = audioExtensions.contains(splitName(relative).ext)
      switch copyIfNeeded(from: url, relative: relative, to: destination, coordinator: coordinator) {
      case .copied:
        if isAudio { result.copied += 1 }
      case .skipped:
        if isAudio { result.skipped += 1 }
      case .failed:
        result.failed += 1
      }
      done += 1
      progress?(done, plan.count)
    }

    // 一首歌都没有（只有封面之类）：把刚建出来的目录收掉，别在「文件」里留空壳。
    if result.audioFound == 0 {
      try? FileManager.default.removeItem(at: destination)
    }
    return result
  }

  private static func listDirectory(_ url: URL) throws -> [URL] {
    try FileManager.default.contentsOfDirectory(
      at: url, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey], options: [])
  }

  private enum CopyOutcome {
    case copied, skipped, failed
  }

  private static func copyIfNeeded(
    from source: URL, relative: String, to folder: URL, coordinator: NSFileCoordinator
  ) -> CopyOutcome {
    let files = FileManager.default
    let parts = relative.split(separator: "/").map { String($0) }
    guard let fileName = parts.last else { return .failed }
    let directory = parts.dropLast().reduce(folder) {
      $0.appendingPathComponent($1, isDirectory: true)
    }
    let destination = directory.appendingPathComponent(fileName)

    let size = (try? source.resourceValues(forKeys: [.fileSizeKey]))?.fileSize
    let existing = (try? destination.resourceValues(forKeys: [.fileSizeKey]))?.fileSize
    if let size, let existing, size == existing { return .skipped }

    // 源在沙盒外（iCloud 云盘、别的 App 的文件夹）：经 NSFileCoordinator 读，没下载到
    // 本地的文件它会先拉下来。
    var coordinationError: NSError?
    var copyError: Error?
    coordinator.coordinate(readingItemAt: source, options: [], error: &coordinationError) { readURL in
      do {
        try files.createDirectory(at: directory, withIntermediateDirectories: true)
        // 先拷到 .part 再改名：拷一半被打断不会留下一个「看着完整」的坏文件，下次导入
        // 也不会因为同大小判断把它当成已经导入。
        let temporary = directory.appendingPathComponent("." + fileName + ".part")
        try? files.removeItem(at: temporary)
        try files.copyItem(at: readURL, to: temporary)
        // 同名不同大小：换成新的（旧的多半是上回没拷完的，或者用户改过标签）。
        try? files.removeItem(at: destination)
        try files.moveItem(at: temporary, to: destination)
      } catch {
        copyError = error
      }
    }
    if coordinationError != nil || copyError != nil { return .failed }
    return .copied
  }
}
