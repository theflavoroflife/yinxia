// 「曲目 id → 能交给播放后端的地址」的开关（design.md §23.4）。电脑 / 手机上是
// TrackResolver（曲源登录、离线缓存、本机媒体代理都在它里面，sources/
// providers.dart）；网页上就是网页服务的 `/api/audio/{id}`。拼装 PlayerService 的
// player_providers.dart 经这里拿，不直接 import sources/providers.dart（那个文件在
// 网页上编不了）。
//
// 条件 import 的分析器只看写在最前面的那一条地址（design.md §23.4 末尾）：两边对外
// 的东西一样，都是 trackPathResolverProvider。
export 'track_path_resolver_web.dart'
    if (dart.library.io) 'track_path_resolver_io.dart';
