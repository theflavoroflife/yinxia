// Dart 这边的方法名单和核心 dispatch 表是不是一一对应。
//
// 这组用例的价值在于**捕捉漂移**：核心里改了个方法名、或者加了个新方法，
// 光看代码不会发现 Dart 这边还停在旧名字上——直到某个按钮点下去才报
// method_not_found。
import 'package:flutter_test/flutter_test.dart';
import 'package:yinxia/core/ffi/core_client.dart';
import 'package:yinxia/core/ffi/core_methods.dart';

import '../../core_test_util.dart';

void main() {
  test('the method list has no duplicates', () {
    expect(CoreMethods.kAllMethods.toSet(), hasLength(CoreMethods.kAllMethods.length));
  });

  group('method table', skip: coreLibraryAvailable ? null : kNoCoreLibraryReason, () {
    test('every listed method is registered in the core', () async {
      final f = await CoreFixture.open();
      final missing = <String>[];
      for (final method in CoreMethods.kAllMethods) {
        try {
          // 空参数：多半会得到 invalid_arg，那也证明方法名被认出来了。
          // 真跑起来的那几个（app.info / *.list / scan.start）在全新的
          // 临时数据目录上都是无害的。
          await f.core.call(method);
        } on CoreException catch (e) {
          if (e.code == CoreErrorCodes.methodNotFound) missing.add(method);
        }
      }
      expect(missing, isEmpty, reason: 'Dart 列了这些方法，核心却不认识');
    });

    test('a name outside the list really is unknown', () async {
      // 反过来证一下上一条不是"核心对什么名字都说 ok"。
      final f = await CoreFixture.open();
      await expectLater(
        f.core.call('library.tracks.querty'),
        throwsA(isA<CoreException>()
            .having((e) => e.code, 'code', CoreErrorCodes.methodNotFound)),
      );
    });
  });
}
