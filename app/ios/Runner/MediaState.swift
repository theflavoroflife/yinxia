// 系统播放控制里不碰 UIKit / AVFoundation 的那一半（design.md §20.4 / §20.7 阶段 1）：
// 把 Dart 推过来的 media 参数解成值类型、算锁屏进度条要的数、判 openUrl 放不放行、
// 定「播放 / 暂停」合一键和来电打断之后该发哪个按钮。
//
// 这个文件只 import Foundation——是为了能在 macOS 上用 swiftc 单独编出来跑用例
// （app/ios/bridge_tests，CI 的 ios.yml「Swift 桥接逻辑单测」一步）。真正碰系统的
// 那一半在 MediaBridge.swift。参数的键名和取值见 lib/platform/desktop_host.dart 的
// 文件头；协议和 Android 的 MediaBridge.kt 一模一样，MediaControlsController 三个
// 平台共用。

import Foundation

/// Dart → 原生的 media 参数（lib/platform/media_controls.dart 的 MediaState.toMap()）。
struct MediaState: Equatable {
  enum Status: String {
    case playing
    case paused
    case stopped
    case closed
  }

  var status: Status = .closed
  /// 曲目稳定 id（空串 = 试听流或未知），用于外部内容标识与收藏按钮开关。
  var trackId = ""
  var title = ""
  var artist = ""
  var album = ""
  /// 封面图片的绝对路径；空串 = 没有。
  var coverPath = ""
  var canPrevious = false
  var canNext = false
  /// 是否已收藏（驱动锁屏 likeCommand 星星高亮状态）。
  var isFavorite = false
  /// 已播到哪、一共多长，毫秒。时长未知（流）时 Dart 给 0。
  var positionMs = 0
  var durationMs = 0
  /// 播放速率（0.5 / 1 / 2……）。
  var rate = 1.0

  init() {}

  /// 参数不是字典、或者 status 不认识：返回 nil（调用方回 bad_args）。缺的键按
  /// 默认值补，类型不对的当成缺——别让一次坏推送把通道堵死。
  init?(arguments: Any?) {
    guard let map = arguments as? [String: Any] else { return nil }
    guard let parsed = Status(rawValue: Self.string(map["status"])) else { return nil }
    status = parsed
    trackId = Self.string(map["trackId"])
    title = Self.string(map["title"])
    artist = Self.string(map["artist"])
    album = Self.string(map["album"])
    coverPath = Self.string(map["coverPath"])
    canPrevious = Self.bool(map["canPrevious"])
    canNext = Self.bool(map["canNext"])
    isFavorite = Self.bool(map["isFavorite"])
    positionMs = max(0, Self.int(map["positionMs"]))
    durationMs = max(0, Self.int(map["durationMs"]))
    rate = Self.double(map["rate"]) ?? 1
  }

  private static func string(_ value: Any?) -> String {
    value as? String ?? ""
  }

  private static func double(_ value: Any?) -> Double? {
    (value as? NSNumber)?.doubleValue
  }

  /// Flutter 的标准编解码把 Dart 的 int / bool 都送成 NSNumber。
  private static func int(_ value: Any?) -> Int {
    guard let number = value as? NSNumber else { return 0 }
    return number.intValue
  }

  private static func bool(_ value: Any?) -> Bool {
    guard let number = value as? NSNumber else { return false }
    return number.boolValue
  }

  var isPlaying: Bool { status == .playing }

  /// 锁屏 / 控制中心 / 耳机线控上只有一个「播放 / 暂停」键（togglePlayPauseCommand），
  /// 系统不替我们按当前状态拆成两个：在播就发「暂停」，不在播就发「播放」。Dart 那边
  /// MediaControlsController._onButton 还会再判一次「要的状态和现在不同才动」，连按不抖。
  var toggleButton: String {
    isPlaying ? "pause" : "play"
  }

  /// 系统按「已播时间 + 速率 × 流逝时间」自己走锁屏上的进度条（所以 Dart 那边隔几秒
  /// 才校一次）。暂停时速率必须是 0，否则进度条会接着往前走。
  var playbackRate: Double {
    isPlaying ? rate : 0
  }

  var elapsedSeconds: Double {
    Double(positionMs) / 1000
  }

  var durationSeconds: Double {
    Double(durationMs) / 1000
  }

  /// 锁屏第二行文案（参照网易云锁屏卡片）：歌手与专辑同时存在且不同时拼成 `歌手 / 专辑`。
  var displaySubtitle: String {
    if !artist.isEmpty && !album.isEmpty && album != artist {
      return "\(artist) / \(album)"
    }
    return artist.isEmpty ? album : artist
  }
}

/// 来电、Siri、别的 App 抢声音时怎么办（AVAudioSession 的打断通知）。和 Android 那边
/// 「临时失去焦点时正在播，焦点回来就接着播」（MediaBridge.kt 的 resumeOnFocusGain）
/// 是同一条规矩：开始时正在播就记下来，结束时系统说可以接着播才接着播。
struct InterruptionPolicy {
  private var resumeWhenEnded = false

  /// 打断开始：正在播就记下来。总是回「暂停」——mpv 自己不知道被打断了，不暂停的话
  /// 歌会继续默默往前走。
  mutating func began(isPlaying: Bool) -> String {
    resumeWhenEnded = isPlaying
    return "pause"
  }

  /// 打断结束。系统说了可以接着播（shouldResume）、而且打断之前正在播，才回「播放」。
  mutating func ended(shouldResume: Bool) -> String? {
    defer { resumeWhenEnded = false }
    return shouldResume && resumeWhenEnded ? "play" : nil
  }
}

/// openUrl 的白名单（和 Android 的 MediaBridge.kt 同一张）：只放行登录页和「查看来源」
/// 用得到的几个域名前缀。Dart 那边传来的地址来自在线曲源，不当成可信输入。
enum OpenUrlPolicy {
  static let allowedPrefixes = [
    "https://accounts.google.com/o/oauth2/v2/auth?",
    "https://openapi.baidu.com/device",
    "https://www.jamendo.com/",
    "https://archive.org/",
  ]

  /// 换行会让原生的 open 判不了地址（Android 那边也一样拦）。
  static func isAllowed(_ url: String) -> Bool {
    if url.contains("\n") || url.contains("\r") { return false }
    return allowedPrefixes.contains { url.hasPrefix($0) }
  }

  /// 从 Dart 传来的参数里取出可以打开的地址。参数的形状是 {url: …}（DesktopHost.openUrl），
  /// 不是一个裸字符串；形状不对、不在白名单里、拼不成 URL 的都回 nil（调用方回
  /// invalid_url）。
  static func allowedUrl(in arguments: Any?) -> URL? {
    guard let text = (arguments as? [String: Any])?["url"] as? String,
      isAllowed(text) else { return nil }
    return URL(string: text)
  }
}
