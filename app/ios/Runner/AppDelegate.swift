import Flutter
import UIKit

@main
@objc class AppDelegate: FlutterAppDelegate, FlutterImplicitEngineDelegate {
  // 通道 yinxia/desktop / yinxia/storage 的 iOS 实现（design.md §20.4）。要拿着不放：
  // 通道的回调里只留弱引用，没人拿着这两个对象的话发完第一个调用就被回收了。
  private var mediaBridge: MediaBridge?
  private var storageBridge: StorageBridge?

  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }

  func didInitializeImplicitFlutterEngine(_ engineBridge: FlutterImplicitEngineBridge) {
    GeneratedPluginRegistrant.register(with: engineBridge.pluginRegistry)
    let messenger = engineBridge.applicationRegistrar.messenger()
    mediaBridge = MediaBridge.register(messenger: messenger)
    storageBridge = StorageBridge.register(messenger: messenger)
  }
}
