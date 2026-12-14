// 歌单详情页「随身携带」开关（design.md §6.7 的 L2 文件同步）的开关文件。
// 电脑 / 手机上是原来歌单详情页里的那个按钮（钉住离线缓存、开着同步时再跑一轮
// L2 规划）；网页上不做（design.md §23.4），恒为一个不占地方的白块。歌单详情页
// 经这里拿，不直接 import sync/providers.dart、l2_sync.dart（它们在网页上编不了）。
export 'carry_button_stub.dart' if (dart.library.io) 'carry_button_io.dart';
