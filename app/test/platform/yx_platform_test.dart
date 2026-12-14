// YxPlatform（design.md §23.4「三种手法」第 2 条）：原生上和 dart:io 的 Platform
// 一致、网页那一支全是「不是」，以及 lib/ 里没有人绕过它直接写 `Platform.`
// （网页上没有 dart:io，写了的文件就编不过）。
import 'dart:io' show Directory, File, Platform;

import 'package:yinxia/platform/yx_platform.dart';
import 'package:yinxia/platform/yx_platform_stub.dart' as stub;
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('原生上各项和 dart:io 的 Platform 相同', () {
    expect(YxPlatform.isWeb, isFalse);
    expect(YxPlatform.isWindows, Platform.isWindows);
    expect(YxPlatform.isAndroid, Platform.isAndroid);
    expect(YxPlatform.isIOS, Platform.isIOS);
    expect(YxPlatform.isLinux, Platform.isLinux);
    expect(YxPlatform.isMacOS, Platform.isMacOS);
    expect(YxPlatform.pathSeparator, Platform.pathSeparator);
    expect(YxPlatform.operatingSystem, Platform.operatingSystem);
    expect(YxPlatform.environment, Platform.environment);
    expect(YxPlatform.resolvedExecutable, Platform.resolvedExecutable);
  });

  test('网页那一支：平台判断全是假，分隔符是斜杠，没有可执行文件', () {
    expect(stub.YxPlatform.isWeb, isTrue);
    expect(stub.YxPlatform.isWindows, isFalse);
    expect(stub.YxPlatform.isAndroid, isFalse);
    expect(stub.YxPlatform.isIOS, isFalse);
    expect(stub.YxPlatform.isLinux, isFalse);
    expect(stub.YxPlatform.isMacOS, isFalse);
    expect(stub.YxPlatform.pathSeparator, '/');
    expect(stub.YxPlatform.operatingSystem, 'web');
    expect(stub.YxPlatform.environment, isEmpty);
    expect(() => stub.YxPlatform.resolvedExecutable, throwsUnsupportedError);
  });

  test('lib/ 里只有 yx_platform_io.dart 直接写 Platform.', () {
    final offending = <String>[];
    for (final entity in Directory('lib').listSync(recursive: true)) {
      if (entity is! File || !entity.path.endsWith('.dart')) continue;
      final path = entity.path.replaceAll('\\', '/');
      if (path.endsWith('lib/platform/yx_platform_io.dart')) continue;
      final lines = entity.readAsLinesSync();
      for (var i = 0; i < lines.length; i++) {
        // 注释里提到的不算。
        final code = lines[i].replaceFirst(RegExp(r'//.*$'), '');
        if (RegExp(r'(^|[^A-Za-z_])Platform\.').hasMatch(code)) {
          offending.add('$path:${i + 1}');
        }
      }
    }
    expect(offending, isEmpty,
        reason: '直接写了 Platform. 的地方要改成 YxPlatform.（design.md §23.4）');
  });
}
