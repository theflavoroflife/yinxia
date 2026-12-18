// Runner/MediaState.swift 的用例（入口和断言在 main.swift）。map 的形状照
// lib/platform/media_controls.dart 的 MediaState.toMap()；Flutter 的标准编解码把
// Dart 的 bool / int / double 都送成 NSNumber，所以这里特意混着 NSNumber 传。

import Foundation

private func number(_ value: Int) -> NSNumber {
  NSNumber(value: value)
}

func testMediaStatePlaying() throws {
  let map: [String: Any] = [
    "status": "playing",
    "trackId": "t-1",
    "title": "歌",
    "artist": "歌手",
    "album": "专辑",
    "coverPath": "/tmp/cover.jpg",
    "canPrevious": NSNumber(value: true),
    "canNext": true,
    "isFavorite": NSNumber(value: true),
    "positionMs": number(61_500),
    "durationMs": 240_000,
    "rate": 1.5,
  ]
  let state = MediaState(arguments: map)
  guard let state = state else {
    expect(false, "正在播的参数应该解得出来")
    return
  }
  expectEqual(state.status, .playing, "status")
  expectEqual(state.trackId, "t-1", "trackId")
  expectEqual(state.title, "歌", "title")
  expectEqual(state.displaySubtitle, "歌手 / 专辑", "displaySubtitle")
  expectEqual(state.coverPath, "/tmp/cover.jpg", "coverPath")
  expect(state.canPrevious && state.canNext, "canPrevious / canNext")
  expect(state.isFavorite, "isFavorite")
  expect(state.isPlaying, "isPlaying")
  // 锁屏上只有一个合一键：正在播就发「暂停」。
  expectEqual(state.toggleButton, "pause", "toggleButton")
  expectEqual(state.playbackRate, 1.5, "playbackRate")
  expectEqual(state.elapsedSeconds, 61.5, "elapsedSeconds")
  expectEqual(state.durationSeconds, 240, "durationSeconds")

  let artistOnly = MediaState(arguments: ["status": "playing", "artist": "王菲"])
  expectEqual(artistOnly?.displaySubtitle, "王菲", "仅歌手")
  let albumOnly = MediaState(arguments: ["status": "playing", "album": "寓言"])
  expectEqual(albumOnly?.displaySubtitle, "寓言", "仅专辑")
  let sameName = MediaState(arguments: ["status": "playing", "artist": "周杰伦", "album": "周杰伦"])
  expectEqual(sameName?.displaySubtitle, "周杰伦", "歌手与专辑同名不重复拼")
}

func testMediaStatePaused() throws {
  for status in ["paused", "stopped"] {
    let state = MediaState(arguments: ["status": status, "title": "歌"])
    guard let state = state else {
      expect(false, "\(status) 应该解得出来")
      continue
    }
    expect(!state.isPlaying, "\(status) 不算正在播")
    expectEqual(state.toggleButton, "play", "\(status) 的 toggleButton")
    // 暂停时速率给 0，否则锁屏上的进度条会接着往前走。
    expectEqual(state.playbackRate, 0, "\(status) 的 playbackRate")
  }
}

func testMediaStateToleratesBadInput() throws {
  // 不是字典、没有 status、status 不认识：都解不出来（调用方回 bad_args）。
  let noStatus: [String: Any] = ["title": "歌"]
  let unknownStatus: [String: Any] = ["status": "buffering"]
  let bareMap: [String: Any] = ["status": "stopped"]
  expect(MediaState(arguments: nil) == nil, "nil 参数")
  expect(MediaState(arguments: "playing") == nil, "字符串参数")
  expect(MediaState(arguments: noStatus) == nil, "缺 status")
  expect(MediaState(arguments: unknownStatus) == nil, "不认识的 status")

  // 缺的键按默认值补。
  let bare = MediaState(arguments: bareMap)
  expectEqual(bare?.title, "", "缺 title")
  expectEqual(bare?.canNext, false, "缺 canNext")
  expectEqual(bare?.positionMs, 0, "缺 positionMs")
  expectEqual(bare?.rate, 1, "缺 rate")

  // 类型不对的当成缺；负的进度截到 0。
  let oddMap: [String: Any] = [
    "status": "paused", "title": 42, "positionMs": "abc", "durationMs": -9, "rate": "x",
  ]
  let odd = MediaState(arguments: oddMap)
  expectEqual(odd?.title, "", "title 不是字符串")
  expectEqual(odd?.positionMs, 0, "positionMs 不是数字")
  expectEqual(odd?.durationMs, 0, "durationMs 是负的")
  expectEqual(odd?.rate, 1, "rate 不是数字")
}

func testInterruptionPolicy() throws {
  var policy = InterruptionPolicy()
  // 来电时正在播：先暂停，挂了电话系统说可以接着播，就接着播。
  expectEqual(policy.began(isPlaying: true), "pause", "打断开始")
  expectEqual(policy.ended(shouldResume: true), "play", "打断结束，可以接着播")
  // 打断之前就没在播：结束后什么都不发。
  expectEqual(policy.began(isPlaying: false), "pause", "打断开始（没在播）")
  expectEqual(policy.ended(shouldResume: true), nil, "没在播就不接着播")
  // 系统不让接着播（比如用户在通话里改用了别的 App）。
  expectEqual(policy.began(isPlaying: true), "pause", "打断开始")
  expectEqual(policy.ended(shouldResume: false), nil, "系统没让接着播")
  // 记的状态用完就清，不会带到下一次打断里。
  expectEqual(policy.ended(shouldResume: true), nil, "没有打断开始就没有接着播")
}

func testOpenUrlPolicy() throws {
  // 和 Android 的 MediaBridge.kt 同一张白名单。
  expect(OpenUrlPolicy.isAllowed("https://accounts.google.com/o/oauth2/v2/auth?client_id=x"), "Google 登录页")
  expect(OpenUrlPolicy.isAllowed("https://openapi.baidu.com/device?code=1"), "百度网盘设备码页")
  expect(OpenUrlPolicy.isAllowed("https://www.jamendo.com/album/1"), "Jamendo")
  expect(OpenUrlPolicy.isAllowed("https://archive.org/details/x"), "Archive.org")
  // 别的地址、降级成 http 的、夹了换行的都不放行。
  expect(!OpenUrlPolicy.isAllowed("https://example.com/"), "别的域名")
  expect(!OpenUrlPolicy.isAllowed("http://accounts.google.com/o/oauth2/v2/auth?x"), "http")
  expect(!OpenUrlPolicy.isAllowed("https://accounts.google.com.evil.example/v2/auth?x"), "仿冒前缀")
  expect(!OpenUrlPolicy.isAllowed("https://www.jamendo.com/\nhttps://evil.example/"), "夹换行")
  expect(!OpenUrlPolicy.isAllowed(""), "空地址")

  // Dart 传的是 {url: …}（DesktopHost.openUrl），不是一个裸字符串。
  let picked: [String: Any] = ["url": "https://www.jamendo.com/album/1"]
  expect(OpenUrlPolicy.allowedUrl(in: picked) != nil, "形状对、在白名单里")
  expect(OpenUrlPolicy.allowedUrl(in: "https://www.jamendo.com/") == nil, "裸字符串不是 Dart 的形状")
  let other: [String: Any] = ["url": "https://example.com/"]
  expect(OpenUrlPolicy.allowedUrl(in: other) == nil, "形状对、不在白名单里")
}
