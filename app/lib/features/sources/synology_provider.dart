// 群晖 QuickConnect 只读音乐源的条件导出开关（design.md §23）：
// 桌面 / 移动走 synology_provider_io.dart（dart:io），网页端走 stub，
// 不增加 web_compat_test.dart 的基线。
export 'synology_provider_stub.dart'
    if (dart.library.io) 'synology_provider_io.dart';
