// iOS 的系统播放控制（design.md §20.4 / §20.7 阶段 1）：通道 `yinxia/desktop` 的 iOS
// 一半，Android 那边是 MediaBridge.kt。协议不改（lib/platform/desktop_host.dart 的
// 文件头）：Dart → 这里 media / openUrl / moveTaskToBack；这里 → Dart mediaButton /
// mediaSeek / audioDeviceChanged。
//
// 管四件事：
//  · AVAudioSession：播放类别 + 后台出声（Info.plist 的 UIBackgroundModes = audio）。
//    media_kit 自己不配音频会话，不配的话切到后台声音就停。
//  · 锁屏 / 控制中心 / 耳机线控：MPNowPlayingInfoCenter 的信息和 MPRemoteCommandCenter
//    的按键。
//  · 来电、Siri 这类打断：开始就暂停（mpv 不知道自己被打断了），结束后系统说可以
//    接着播才接着播。
//  · 拔耳机：通知 Dart（audioDeviceChanged），停不停由那边的「拔耳机时暂停」设置定。
// 播放本身在 media_kit（libmpv）里，这一层只管「系统看到的样子」和把按键送回去。
// 这边的状态只在主线程上改（通知和按键不一定从主线程来，进来看一眼是不是）。

import AVFoundation
import Flutter
import Foundation
import MediaPlayer
import UIKit

final class MediaBridge: NSObject {
  private let channel: FlutterMethodChannel
  private var state = MediaState()
  private var interruption = InterruptionPolicy()
  private var sessionActive = false
  private var artworkPath: String?
  private var artwork: MPMediaItemArtwork?
  private lazy var defaultArtwork: MPMediaItemArtwork = Self.makeDefaultArtwork()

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

  static func register(messenger: FlutterBinaryMessenger) -> MediaBridge {
    let bridge = MediaBridge(
      channel: FlutterMethodChannel(name: "yinxia/desktop", binaryMessenger: messenger))
    bridge.configureAudioSession()
    bridge.installRemoteCommands()
    bridge.installObservers()
    return bridge
  }

  deinit {
    NotificationCenter.default.removeObserver(self)
  }

  /// 启动时就定成播放类别：静音键不再压掉音乐，后台才能继续出声。激活留到真正
  /// 开始播放的时候——没在播就占着会话，别的 App 的歌停了却轮不到我们出声。
  private func configureAudioSession() {
    do {
      try AVAudioSession.sharedInstance().setCategory(.playback, mode: .default, options: [])
    } catch {
      NSLog("yinxia: AVAudioSession setCategory 失败：\(error.localizedDescription)")
    }
  }

  private func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    switch call.method {
    case "media":
      guard let next = MediaState(arguments: call.arguments) else {
        result(FlutterError(code: "bad_args", message: "media: status missing or unknown", details: nil))
        return
      }
      apply(next)
      result(nil)
    case "openUrl":
      openUrl(call.arguments, result: result)
    case "moveTaskToBack":
      // Android 首页按返回键退到后台用的（§18.7）；iOS 没有这个手势，Dart 侧也只在
      // Android 上调。真调到了就当成功。
      result(nil)
    default:
      result(FlutterMethodNotImplemented)
    }
  }

  // MARK: - 状态

  private func apply(_ next: MediaState) {
    let wasPlaying = state.isPlaying
    state = next
    if next.status == .closed {
      // 播放器关了：锁屏上不再挂我们这张卡，音频会话也还回去（别的 App 可以接着响）。
      artworkPath = nil
      artwork = nil
      MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
      MPNowPlayingInfoCenter.default().playbackState = .stopped
      let center = MPRemoteCommandCenter.shared()
      center.likeCommand.isEnabled = false
      center.likeCommand.isActive = false
      setSessionActive(false)
      return
    }
    if next.isPlaying && !wasPlaying { setSessionActive(true) }
    loadArtwork(next.coverPath)
    pushNowPlayingInfo()
  }

  private func setSessionActive(_ active: Bool) {
    guard active != sessionActive else { return }
    let session = AVAudioSession.sharedInstance()
    do {
      if active {
        try session.setActive(true)
      } else {
        try session.setActive(false, options: .notifyOthersOnDeactivation)
      }
      sessionActive = active
    } catch {
      NSLog("yinxia: AVAudioSession setActive(\(active)) 失败：\(error.localizedDescription)")
    }
  }

  private func pushNowPlayingInfo() {
    var info: [String: Any] = [
      MPMediaItemPropertyTitle: state.title,
      MPMediaItemPropertyArtist: state.displaySubtitle,
      MPMediaItemPropertyAlbumTitle: state.album,
      MPMediaItemPropertyPlaybackDuration: state.durationSeconds,
      MPNowPlayingInfoPropertyElapsedPlaybackTime: state.elapsedSeconds,
      MPNowPlayingInfoPropertyPlaybackRate: state.playbackRate,
      MPNowPlayingInfoPropertyDefaultPlaybackRate: 1.0,
      MPNowPlayingInfoPropertyMediaType: MPNowPlayingInfoMediaType.audio.rawValue,
      MPMediaItemPropertyArtwork: artwork ?? defaultArtwork,
    ]
    if !state.trackId.isEmpty {
      info[MPNowPlayingInfoPropertyExternalContentIdentifier] = state.trackId
    }
    MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    MPNowPlayingInfoCenter.default().playbackState = state.isPlaying ? .playing : .paused
    let center = MPRemoteCommandCenter.shared()
    center.previousTrackCommand.isEnabled = state.canPrevious
    center.nextTrackCommand.isEnabled = state.canNext
    center.likeCommand.isEnabled = !state.trackId.isEmpty
    center.likeCommand.isActive = state.isFavorite
  }

  /// 封面按路径缓存：Dart 每次状态变化都推 media，不能每回都解码一遍。
  private func loadArtwork(_ path: String) {
    if path == artworkPath && (path.isEmpty || artwork != nil) { return }
    artworkPath = path
    artwork = nil
    guard !path.isEmpty else { return }
    DispatchQueue.global(qos: .userInitiated).async { [weak self] in
      guard let decoded = UIImage(contentsOfFile: path) else { return }
      let image = decoded.preparingForDisplay() ?? decoded
      DispatchQueue.main.async {
        guard let self = self, self.artworkPath == path else { return }
        self.artwork = MPMediaItemArtwork(boundsSize: image.size) { _ in image }
        self.pushNowPlayingInfo()
      }
    }
  }

  /// 无封面时的精致黑胶占位图（与 Android 端统一暗酒红视觉），避免锁屏卡片左上角空缺。
  private static func makeDefaultArtwork() -> MPMediaItemArtwork {
    let size = CGSize(width: 320, height: 320)
    let renderer = UIGraphicsImageRenderer(size: size)
    let image = renderer.image { ctx in
      let cg = ctx.cgContext
      let rect = CGRect(origin: .zero, size: size)
      let center = CGPoint(x: size.width / 2, y: size.height / 2)

      let colors = [
        UIColor(red: 74 / 255, green: 26 / 255, blue: 40 / 255, alpha: 1).cgColor,
        UIColor(red: 34 / 255, green: 14 / 255, blue: 22 / 255, alpha: 1).cgColor,
        UIColor(red: 18 / 255, green: 10 / 255, blue: 14 / 255, alpha: 1).cgColor,
      ] as CFArray
      if let gradient = CGGradient(
        colorsSpace: CGColorSpaceCreateDeviceRGB(),
        colors: colors,
        locations: [0, 0.58, 1]
      ) {
        cg.drawRadialGradient(
          gradient,
          startCenter: CGPoint(x: center.x, y: center.y * 0.85),
          startRadius: 0,
          endCenter: center,
          endRadius: size.width * 0.78,
          options: [.drawsAfterEndLocation]
        )
      } else {
        UIColor(red: 34 / 255, green: 14 / 255, blue: 22 / 255, alpha: 1).setFill()
        cg.fill(rect)
      }

      // 暗黑胶唱片底盘
      let discRadius = size.width * 0.36
      UIColor(red: 24 / 255, green: 20 / 255, blue: 24 / 255, alpha: 1).setFill()
      UIBezierPath(
        ovalIn: CGRect(
          x: center.x - discRadius,
          y: center.y - discRadius,
          width: discRadius * 2,
          height: discRadius * 2
        )
      ).fill()

      // 唱片纹理环
      UIColor.white.withAlphaComponent(0.12).setStroke()
      for factor in [CGFloat(0.94), 0.82, 0.70, 0.58] {
        let r = discRadius * factor
        let ring = UIBezierPath(
          ovalIn: CGRect(x: center.x - r, y: center.y - r, width: r * 2, height: r * 2)
        )
        ring.lineWidth = 1.6
        ring.stroke()
      }

      // 中心网易红质感圆标
      let labelRadius = discRadius * 0.44
      UIColor(red: 236 / 255, green: 65 / 255, blue: 65 / 255, alpha: 1).setFill()
      UIBezierPath(
        ovalIn: CGRect(
          x: center.x - labelRadius,
          y: center.y - labelRadius,
          width: labelRadius * 2,
          height: labelRadius * 2
        )
      ).fill()

      // 白色音符剪影
      UIColor.white.withAlphaComponent(0.95).setFill()
      let stemLeft = center.x + 1
      let stemTop = center.y - 22
      let stemBottom = center.y + 12
      UIBezierPath(
        roundedRect: CGRect(x: stemLeft, y: stemTop, width: 6.5, height: stemBottom - stemTop),
        cornerRadius: 3
      ).fill()
      let flag = UIBezierPath()
      flag.move(to: CGPoint(x: stemLeft + 3, y: stemTop))
      flag.addLine(to: CGPoint(x: stemLeft + 21, y: stemTop + 6))
      flag.addLine(to: CGPoint(x: stemLeft + 21, y: stemTop + 14.5))
      flag.addLine(to: CGPoint(x: stemLeft + 3, y: stemTop + 8.5))
      flag.close()
      flag.fill()
      UIBezierPath(
        ovalIn: CGRect(x: stemLeft - 15, y: stemBottom - 9, width: 21, height: 21)
      ).fill()
    }
    return MPMediaItemArtwork(boundsSize: size) { _ in image }
  }

  // MARK: - 按键 → Dart

  private func installRemoteCommands() {
    let center = MPRemoteCommandCenter.shared()
    _ = center.playCommand.addTarget { [weak self] _ in
      self?.send("play")
      return .success
    }
    _ = center.pauseCommand.addTarget { [weak self] _ in
      self?.send("pause")
      return .success
    }
    // 系统不替我们按「正在播」拆成播放 / 暂停，按上次推过来的状态自己拆。
    _ = center.togglePlayPauseCommand.addTarget { [weak self] _ in
      guard let self = self else { return .success }
      self.send(self.state.toggleButton)
      return .success
    }
    _ = center.nextTrackCommand.addTarget { [weak self] _ in
      self?.send("next")
      return .success
    }
    _ = center.previousTrackCommand.addTarget { [weak self] _ in
      self?.send("previous")
      return .success
    }
    // 锁屏左下角星星（收藏 / 取消收藏），参照网易云 iOS 锁屏卡片。
    center.likeCommand.localizedTitle = "收藏"
    center.likeCommand.localizedShortTitle = "收藏"
    _ = center.likeCommand.addTarget { [weak self] _ in
      self?.send("favorite")
      return .success
    }
    _ = center.changePlaybackPositionCommand.addTarget { [weak self] event in
      if let event = event as? MPChangePlaybackPositionCommandEvent, event.positionTime.isFinite {
        let milliseconds = Int(max(0, event.positionTime) * 1000)
        self?.channel.invokeMethod("mediaSeek", arguments: milliseconds)
      }
      return .success
    }
  }

  private func send(_ button: String) {
    onMain { self.channel.invokeMethod("mediaButton", arguments: button) }
  }

  // MARK: - 系统通知

  private func installObservers() {
    let center = NotificationCenter.default
    let session = AVAudioSession.sharedInstance()
    center.addObserver(self, selector: #selector(handleInterruption(_:)),
                       name: AVAudioSession.interruptionNotification, object: session)
    center.addObserver(self, selector: #selector(handleRouteChange(_:)),
                       name: AVAudioSession.routeChangeNotification, object: session)
  }

  @objc private func handleInterruption(_ notification: Notification) {
    let info = notification.userInfo ?? [:]
    guard let typeRaw = (info[AVAudioSessionInterruptionTypeKey] as? NSNumber)?.uintValue,
          let type = AVAudioSession.InterruptionType(rawValue: typeRaw) else { return }
    onMain {
      switch type {
      case .began:
        self.send(self.interruption.began(isPlaying: self.state.isPlaying))
      case .ended:
        let optionsRaw = (info[AVAudioSessionInterruptionOptionKey] as? NSNumber)?.uintValue ?? 0
        let options = AVAudioSession.InterruptionOptions(rawValue: optionsRaw)
        if let button = self.interruption.ended(shouldResume: options.contains(.shouldResume)) {
          self.send(button)
        }
      @unknown default:
        break
      }
    }
  }

  @objc private func handleRouteChange(_ notification: Notification) {
    let info = notification.userInfo ?? [:]
    guard let reasonRaw = (info[AVAudioSessionRouteChangeReasonKey] as? NSNumber)?.uintValue,
          let reason = AVAudioSession.RouteChangeReason(rawValue: reasonRaw) else { return }
    // 拔耳机 / 断开蓝牙：停不停交给 Dart 的「拔耳机时暂停」设置（和 Windows 一致）。
    guard reason == .oldDeviceUnavailable else { return }
    onMain {
      if self.state.isPlaying {
        self.channel.invokeMethod("audioDeviceChanged", arguments: [String: Any]())
      }
    }
  }

  /// 通知和按键不一定从主线程来；上面的状态只在主线程上改。
  private func onMain(_ body: @escaping () -> Void) {
    if Thread.isMainThread {
      body()
    } else {
      DispatchQueue.main.async(execute: body)
    }
  }

  // MARK: - 打开网页

  private func openUrl(_ arguments: Any?, result: @escaping FlutterResult) {
    guard let target = OpenUrlPolicy.allowedUrl(in: arguments) else {
      result(FlutterError(code: "invalid_url", message: "this address is not allowed", details: nil))
      return
    }
    UIApplication.shared.open(target, options: [:]) { opened in
      result(opened)
    }
  }
}
