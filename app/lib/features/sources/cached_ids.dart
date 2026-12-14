// 「已经缓存到本机的曲目 id」名单的开关（design.md §23.4）。电脑 / 手机上是
// sources/providers.dart 里那一个（读离线缓存索引：缓存目录、来源账号……）；网页上
// 永远是空集——缓存只在电脑上做。曲目行的小字、歌单详情、缓存动作都经这里拿
// cachedTrackIdsProvider，不直接 import sources/providers.dart（那个文件在网页上
// 编不了）。
export 'cached_ids_stub.dart' if (dart.library.io) 'cached_ids_io.dart';
