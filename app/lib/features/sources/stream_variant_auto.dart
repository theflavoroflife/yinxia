// 扫描 Google Drive 结束后按配置在 PC 端后台增量同步省流副本（并清理失效副本）。
// 经条件导出隔开 dart:io，保证不增加 web_compat_test.dart 的挡路基线。
export 'stream_variant_auto_stub.dart'
    if (dart.library.io) 'stream_variant_auto_io.dart';
