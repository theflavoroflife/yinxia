// Runner/MusicImport.swift 的用例（入口和断言在 main.swift）。拷文件的那几条用
// 真的临时目录，不模拟文件系统。

import Foundation

private let audio: Set<String> = ["mp3", "flac", "wav"]

private func write(_ url: URL, _ contents: String) throws {
  try FileManager.default.createDirectory(
    at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
  try contents.write(to: url, atomically: true, encoding: .utf8)
}

private func makeTempDir() throws -> URL {
  let url = FileManager.default.temporaryDirectory
    .appendingPathComponent("yinxia-import-" + UUID().uuidString, isDirectory: true)
  try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
  return url
}

func testImportDecisions() throws {
  let cases: [(String, ImportDecision)] = [
    ("song.mp3", .copy),
    ("Song.FLAC", .copy),
    ("song.mp3.license.json", .copy),
    ("song.lrc", .copy),
    ("cover.jpg", .copy),
    ("Folder.PNG", .copy),
    ("album.webp", .copy),
    ("song.qmcflac.mp3", .copy),
    ("song.ncm", .encrypted),
    ("song.qmcflac", .encrypted),
    ("song.qmc0", .encrypted),
    ("song.mflac", .encrypted),
    ("song.mflac0", .encrypted),
    ("song.mgg", .encrypted),
    ("notes.txt", .skip),
    ("photo.jpg", .skip),
    ("cover.mp4", .skip),
    ("song", .skip),
  ]
  for (name, expected) in cases {
    expectEqual(MusicImport.decision(forFileName: name, audioExtensions: audio), expected, name)
  }
}

func testImportFolderNames() throws {
  expectEqual(MusicImport.splitName("a.b.MP3").base, "a.b", "基名")
  expectEqual(MusicImport.splitName("a.b.MP3").ext, "mp3", "扩展名（转小写）")
  expectEqual(MusicImport.splitName("mp3").ext, "", "没有扩展名")

  expectEqual(MusicImport.destinationFolderName(for: "我的歌"), "我的歌", "照搬")
  expectEqual(MusicImport.destinationFolderName(for: "My:Tunes"), "My-Tunes", "冒号换掉")
  expectEqual(MusicImport.destinationFolderName(for: "  "), "音乐", "空名字")
  // 「Yinxia」是下载目录的名字，不能和导入的文件夹合成一个。
  expectEqual(MusicImport.destinationFolderName(for: "Yinxia"), "Yinxia（导入）", "和下载目录重名")
  expectEqual(MusicImport.destinationFolderName(for: "yinXIa"), "yinXIa（导入）", "重名不分大小写")
  expectEqual(MusicImport.destinationFolderName(for: "yinxia2"), "yinxia2", "只是前缀相同不算重名")
}

func testImportCopiesFiles() throws {
  let root = try makeTempDir()
  defer { try? FileManager.default.removeItem(at: root) }
  let source = root.appendingPathComponent("选中的文件夹", isDirectory: true)
  let documents = root.appendingPathComponent("Documents", isDirectory: true)
  try write(source.appendingPathComponent("a.mp3"), "aaa")
  try write(source.appendingPathComponent("a.lrc"), "[00:01.00]词")
  try write(source.appendingPathComponent("cover.jpg"), "jpg")
  try write(source.appendingPathComponent("notes.txt"), "不拷")
  try write(source.appendingPathComponent("song.ncm"), "加密")
  try write(source.appendingPathComponent(".hidden.mp3"), "隐藏文件")
  try write(source.appendingPathComponent("__MACOSX/x.mp3"), "解压垃圾")
  try write(source.appendingPathComponent("sub/b.flac"), "bbbb")

  var events: [(done: Int, total: Int)] = []
  let result = try MusicImport.importFolder(at: source, into: documents, audioExtensions: audio) {
    events.append(($0, $1))
  }
  let files = FileManager.default
  let expectedFolder = documents.appendingPathComponent("Music", isDirectory: true)
    .appendingPathComponent("选中的文件夹", isDirectory: true)
  expectEqual(result.folder, expectedFolder, "目标目录")
  expectEqual(result.audioFound, 2, "audioFound")
  expectEqual(result.copied, 2, "copied（只数歌）")
  expectEqual(result.skipped, 0, "skipped")
  expectEqual(result.failed, 0, "failed")
  expectEqual(result.encrypted, 1, "encrypted")

  let copied = ["a.mp3", "a.lrc", "cover.jpg", "sub/b.flac"]
  let skipped = ["notes.txt", "song.ncm", ".hidden.mp3", "__MACOSX/x.mp3"]
  for name in copied {
    expect(files.fileExists(atPath: expectedFolder.appendingPathComponent(name).path), "应该拷过来：\(name)")
  }
  for name in skipped {
    expect(!files.fileExists(atPath: expectedFolder.appendingPathComponent(name).path), "不该拷：\(name)")
  }
  // 拷完的目录里不该留下 .part 半成品。
  let leftovers = try files.subpathsOfDirectory(atPath: expectedFolder.path).filter { $0.hasSuffix(".part") }
  expect(leftovers.isEmpty, "不留 .part：\(leftovers)")

  // 进度：开头报一次 0，之后每拷完一个报一次，一共 4 个文件（2 首歌 + 歌词 + 封面）。
  expectEqual(events.first?.done, 0, "第一次进度是 0")
  expectEqual(events.first?.total, 4, "总数")
  expectEqual(events.last?.done, 4, "最后一次进度")
  expectEqual(events.last?.total, 4, "最后一次的总数")
  expectEqual(events.count, 5, "进度回调的次数")
}

func testImportIsRepeatable() throws {
  let files = FileManager.default
  let root = try makeTempDir()
  defer { try? FileManager.default.removeItem(at: root) }
  let source = root.appendingPathComponent("music", isDirectory: true)
  let documents = root.appendingPathComponent("Documents", isDirectory: true)
  try write(source.appendingPathComponent("a.mp3"), "aaa")
  try write(source.appendingPathComponent("b.flac"), "bbbb")
  let folder = documents.appendingPathComponent("Music", isDirectory: true)
    .appendingPathComponent("music", isDirectory: true)

  _ = try MusicImport.importFolder(at: source, into: documents, audioExtensions: audio)
  // 同一个文件夹再导一次：同名同大小的都已经在 App 里，不重拷。
  let again = try MusicImport.importFolder(at: source, into: documents, audioExtensions: audio)
  expectEqual(again.copied, 0, "第二次导入 copied")
  expectEqual(again.skipped, 2, "第二次导入 skipped")
  expectEqual(again.audioFound, 2, "第二次导入 audioFound")

  // 源里的歌换过了（大小不一样）：换成新的。
  try write(source.appendingPathComponent("a.mp3"), "改过的内容")
  let changed = try MusicImport.importFolder(at: source, into: documents, audioExtensions: audio)
  expectEqual(changed.copied, 1, "改过之后 copied")
  expectEqual(changed.skipped, 1, "改过之后 skipped")
  let text = try String(contentsOf: folder.appendingPathComponent("a.mp3"), encoding: .utf8)
  expectEqual(text, "改过的内容", "同名不同大小的文件换成新的")

  // 一首歌都没有的文件夹：不算导入成功，顺手建出来的空目录也收掉。
  let empty = root.appendingPathComponent("只有封面", isDirectory: true)
  try write(empty.appendingPathComponent("cover.jpg"), "jpg")
  let none = try MusicImport.importFolder(at: empty, into: documents, audioExtensions: audio)
  expectEqual(none.audioFound, 0, "没有歌")
  expectEqual(none.copied, 0, "没有歌时 copied")
  expect(!files.fileExists(atPath: none.folder.path), "没有歌时不留空目录")

  // 选中的文件夹读不到：整个导入失败（抛异常），由调用方回 import_failed。
  let missing = root.appendingPathComponent("不存在", isDirectory: true)
  var threw = false
  do {
    _ = try MusicImport.importFolder(at: missing, into: documents, audioExtensions: audio)
  } catch {
    threw = true
  }
  expect(threw, "源文件夹不存在时应该抛异常")
}
