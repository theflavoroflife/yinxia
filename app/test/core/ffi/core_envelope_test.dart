// design.md §4.4 的信封拆解。纯字符串处理，不加载核心库，所以这组用例在
// 任何机器上都能跑（不需要先 cmake --build）。
import 'package:flutter_test/flutter_test.dart';
import 'package:yinxia/core/ffi/core_client.dart';
import 'package:yinxia/core/ffi/core_envelope.dart';

void main() {
  group('unwrapEnvelope', () {
    test('returns data on success', () {
      final data = unwrapEnvelope('{"ok":true,"data":{"rootId":"r1"}}');
      expect(data['rootId'], 'r1');
    });

    test('maps an error envelope onto the §4.4 code', () {
      expect(
        () => unwrapEnvelope(
          '{"ok":false,"error":{"code":"not_found","message":"track t1"}}',
        ),
        throwsA(isA<CoreException>()
            .having((e) => e.code, 'code', CoreErrorCodes.notFound)
            .having((e) => e.message, 'message', 'track t1')),
      );
    });

    test('treats a missing or null data as an empty object', () {
      // 几个 handler 本来就没什么可返回的；调用方不该为此判空。
      expect(unwrapEnvelope('{"ok":true}'), isEmpty);
      expect(unwrapEnvelope('{"ok":true,"data":null}'), isEmpty);
    });

    test('does not treat a non-object data as a result', () {
      // 核心不会这么返回，但真这么返回了也不该把一个 List 硬转成 Map 崩掉。
      expect(unwrapEnvelope('{"ok":true,"data":[1,2]}'), isEmpty);
    });

    test('reports malformed json as internal rather than FormatException', () {
      // UI 只准备处理 CoreException；让 FormatException 漏上去等于每个调用点
      // 都要多 catch 一种异常。
      expect(
        () => unwrapEnvelope('not json at all'),
        throwsA(isA<CoreException>()
            .having((e) => e.code, 'code', CoreErrorCodes.internal)),
      );
    });

    test('reports a non-object envelope as internal', () {
      expect(
        () => unwrapEnvelope('[1,2,3]'),
        throwsA(isA<CoreException>()
            .having((e) => e.code, 'code', CoreErrorCodes.internal)),
      );
    });

    test('reports ok:false without an error object as internal', () {
      expect(
        () => unwrapEnvelope('{"ok":false}'),
        throwsA(isA<CoreException>()
            .having((e) => e.code, 'code', CoreErrorCodes.internal)),
      );
    });

    test('falls back to internal when the code is not a string', () {
      // 核心加了新错误码而 Dart 没跟上时，code 仍然会是字符串，原样透传；
      // 这里测的是形状坏掉的情况。
      expect(
        () => unwrapEnvelope('{"ok":false,"error":{"code":7,"message":"x"}}'),
        throwsA(isA<CoreException>()
            .having((e) => e.code, 'code', CoreErrorCodes.internal)
            .having((e) => e.message, 'message', 'x')),
      );
    });

    test('passes through an unknown code verbatim', () {
      expect(
        () => unwrapEnvelope(
          '{"ok":false,"error":{"code":"brand_new_code","message":"m"}}',
        ),
        throwsA(isA<CoreException>()
            .having((e) => e.code, 'code', 'brand_new_code')),
      );
    });
  });

  test('CoreException prints its code and message', () {
    expect(
      CoreException(CoreErrorCodes.busy, 'scan running').toString(),
      'CoreException(busy): scan running',
    );
  });
}
