// 在线收藏播放直链解析的条件导出开关（design.md §23）：
// 原生端走 aggregatorClientProvider + StreamRelay，网页端走 webAggregatorApiProvider，
// 避免 favorites_page.dart 间接拉入 sources/providers.dart（dart:ffi / dart:io）。
export 'online_favorites_play_stub.dart'
    if (dart.library.io) 'online_favorites_play_io.dart';
