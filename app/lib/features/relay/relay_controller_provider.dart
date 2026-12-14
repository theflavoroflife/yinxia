// 跨设备播放接力的控制器（design.md §21）的开关。电脑 / 手机上是 relay/providers.dart
// 里那一个（跟着同步引擎建，只在网盘投递箱模式下有值）；网页上不做接力（design.md
// §23.4），恒为空——播放栏不出「接力」按钮，壳的提示订阅和退出收尾都是空转。
// 播放栏、接力按钮、壳都经这里拿，不直接 import relay/providers.dart（它要在网页上
// 编不了）。
export 'relay_controller_provider_stub.dart'
    if (dart.library.io) 'relay_controller_provider_io.dart';
