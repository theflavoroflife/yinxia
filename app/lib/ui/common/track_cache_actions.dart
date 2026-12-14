// 曲目菜单里「缓存到本机 / 移除离线缓存」的开关（design.md §23.4）。电脑 / 手机上
// 是原来 track_cells.dart 里的 _cacheTracks（一首一首下 / 删，失败的汇总成一条
// 提示）；网页上不做缓存——菜单里不出这两项（[trackCacheSupported] 为假），函数
// 本身只是占着名字。两个菜单（行尾 ⋯、右键）都经这里拿。
export 'track_cache_actions_stub.dart'
    if (dart.library.io) 'track_cache_actions_io.dart';
