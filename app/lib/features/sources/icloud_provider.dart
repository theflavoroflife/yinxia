// iOS 专属 iCloud Drive（方案 A2：Security-Scoped Bookmark + 按需缓存）。
// 桌面 / 移动走 icloud_provider_io.dart（MethodChannel yinxia/icloud_drive），
// 网页端走 stub，确保 web_compat_test 基线不增长。
export 'icloud_provider_stub.dart'
    if (dart.library.io) 'icloud_provider_io.dart';
