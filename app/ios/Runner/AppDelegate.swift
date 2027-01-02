import Flutter
import UIKit

@main
@objc class AppDelegate: FlutterAppDelegate, FlutterImplicitEngineDelegate {
  // 通道 yinxia/desktop / yinxia/storage / yinxia/credentials / yinxia/web_auth 的 iOS
  // 实现（design.md §20.4）。要拿着不放：通道的回调里只留弱引用，没人拿着这几个对象
  // 的话发完第一个调用就被回收了。
  private var mediaBridge: MediaBridge?
  private var storageBridge: StorageBridge?
  private var credentialBridge: CredentialBridge?
  private var webAuthBridge: WebAuthBridge?
  private var qqWebLoginBridge: QqWebLoginBridge?
  private var iCloudDriveBridge: ICloudDriveBridge?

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
    credentialBridge = CredentialBridge.register(messenger: messenger)
    webAuthBridge = WebAuthBridge.register(messenger: messenger)
    qqWebLoginBridge = QqWebLoginBridge.register(messenger: messenger)
    iCloudDriveBridge = ICloudDriveBridge.register(messenger: messenger)
  }
}
