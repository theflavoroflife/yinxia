// lib/app_version.dart 与 pubspec.yaml 的版本号不许漂移。
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

import 'package:yinxia/app_version.dart';

void main() {
  test('appVersion 等于 pubspec 的 version（+ 前半段）', () {
    final pubspec = File('pubspec.yaml').readAsStringSync();
    final m = RegExp(r'^version:\s*([^+\s]+)', multiLine: true)
        .firstMatch(pubspec);
    expect(m, isNotNull);
    expect(appVersion, m!.group(1));
  });
}
