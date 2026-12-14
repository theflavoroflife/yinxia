// design.md §23.3「配对码」。
import 'package:flutter_test/flutter_test.dart';
import 'package:yinxia/features/webservice/pairing_code.dart';

void main() {
  test('码是 6 位数字，首位不为 0', () {
    final codes = PairingCodes();
    for (var i = 0; i < 50; i++) {
      expect(codes.issue(nowMs: 0), matches(RegExp(r'^[1-9]\d{5}$')));
    }
  });

  test('5 分钟内有效，过了就作废', () {
    var next = 0;
    final codes = PairingCodes(randomInt: (_) => next);
    final code = codes.issue(nowMs: 0);
    expect(code, '100000');
    expect(codes.hasOutstanding(nowMs: 5 * 60 * 1000 - 1), isTrue);
    expect(codes.expiresAtMs, 5 * 60 * 1000);

    expect(codes.verify(code: code, address: 'a', nowMs: 5 * 60 * 1000),
        PairingOutcome.rejected);
    expect(codes.hasOutstanding(nowMs: 5 * 60 * 1000), isFalse);
    // 过期的码再输对也没用。
    expect(codes.verify(code: code, address: 'a', nowMs: 5 * 60 * 1000),
        PairingOutcome.rejected);
  });

  test('一个码只能用一次；再出一个，前一个作废', () {
    var next = 0;
    final codes = PairingCodes(randomInt: (_) => next);
    next = 7;
    final first = codes.issue(nowMs: 0);
    next = 8;
    final second = codes.issue(nowMs: 0);

    expect(codes.verify(code: first, address: 'a', nowMs: 1),
        PairingOutcome.rejected);
    expect(
        codes.verify(code: second, address: 'a', nowMs: 2), PairingOutcome.ok);
    expect(codes.hasOutstanding(nowMs: 3), isFalse);
    expect(codes.verify(code: second, address: 'a', nowMs: 3),
        PairingOutcome.rejected);
  });

  test('连错 10 次，码作废（换个地址也救不回来）', () {
    var next = 0;
    final codes = PairingCodes(randomInt: (_) => next);
    final code = codes.issue(nowMs: 0);
    // 每次换一个地址，避开「同一地址连错 5 次」的那条限制，单看码自己的计数。
    for (var i = 0; i < 9; i++) {
      expect(codes.verify(code: '000000', address: 'a$i', nowMs: 10 + i),
          PairingOutcome.rejected);
      expect(codes.hasOutstanding(nowMs: 10 + i), isTrue);
    }
    // 第 10 次错之后作废。
    expect(codes.verify(code: '000000', address: 'a9', nowMs: 100),
        PairingOutcome.rejected);
    expect(codes.hasOutstanding(nowMs: 101), isFalse);
    expect(codes.verify(code: code, address: 'fresh', nowMs: 102),
        PairingOutcome.rejected);
  });

  test('同一个地址连错 5 次之后一分钟内不受理，一分钟后解禁；别的地址不受影响', () {
    var next = 0;
    final codes = PairingCodes(randomInt: (_) => next);
    final code = codes.issue(nowMs: 0);
    for (var i = 0; i < 5; i++) {
      expect(codes.verify(code: '000000', address: 'evil', nowMs: 1000 + i),
          PairingOutcome.rejected);
    }
    // 第 5 次之后：这个地址连对的码也不受理了。
    expect(codes.verify(code: code, address: 'evil', nowMs: 1100),
        PairingOutcome.blocked);
    expect(codes.verify(code: code, address: 'other', nowMs: 1100),
        PairingOutcome.ok);
    expect(codes.hasOutstanding(nowMs: 1101), isFalse);

    // 换个新码：一分钟之内那个地址还是不受理；过了一分钟就又可以了。
    next = 3;
    final again = codes.issue(nowMs: 2000);
    expect(codes.verify(code: again, address: 'evil', nowMs: 2000 + 59 * 1000),
        PairingOutcome.blocked);
    expect(codes.verify(code: again, address: 'evil', nowMs: 2000 + 61 * 1000),
        PairingOutcome.ok);
  });

  test('clear 作废当前的码', () {
    final codes = PairingCodes();
    codes.issue(nowMs: 0);
    codes.clear();
    expect(codes.hasOutstanding(nowMs: 1), isFalse);
    expect(codes.expiresAtMs, isNull);
  });
}
