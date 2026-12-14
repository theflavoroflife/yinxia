// 平台判断的开关（design.md §23.4「三种手法」第 2 条）：原生那一支读 dart:io 的
// Platform，网页那一支全部回答「不是」。
//
// lib/ 里不要直接写 `Platform.`——网页上没有 dart:io，写到的文件就编不过；
// 一律写 `YxPlatform.isWindows` 这样的，import 这个开关文件。
// test/platform/yx_platform_test.dart 守着「lib/ 里只有 yx_platform_io.dart
// 可以写 `Platform.`」。
export 'yx_platform_stub.dart' if (dart.library.io) 'yx_platform_io.dart';
