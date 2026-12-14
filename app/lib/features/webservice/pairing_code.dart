// design.md §23.3「配对码」：浏览器拿 6 位配对码换会话。
//
// 规矩：码只从电脑上的设置卡出（进程内调 [PairingCodes.issue]，没有任何 HTTP
// 接口能要配对码）；6 位数字，首位不为 0（免得用户对着「012345」纠结要不要输
// 前导零，和 yinxiad 一致）；5 分钟内有效；同一时间只有一个；猜错 10 次作废；
// 同一个地址连错 5 次之后一分钟内不再受理（服务回 429）。
//
// 纯 Dart，不 import dart:io；时间由调用方传进来，用例里可以拨钟。
import 'dart:math';

/// 一次配对尝试的结果。
enum PairingOutcome {
  /// 码对了，码已作废，调用方发会话。
  ok,

  /// 没有有效的码（没发过、过期、已被用过或猜错太多次作废了），或者码不对。
  rejected,

  /// 这个地址刚才错得太多，一分钟内不受理（HTTP 429）。
  blocked,
}

class PairingCodes {
  PairingCodes({
    this.validity = const Duration(minutes: 5),
    this.maxWrongPerCode = 10,
    this.maxWrongPerAddress = 5,
    this.addressBlock = const Duration(minutes: 1),
    int Function(int max)? randomInt,
  }) : _randomInt = randomInt ?? Random.secure().nextInt;

  final Duration validity;
  final int maxWrongPerCode;
  final int maxWrongPerAddress;
  final Duration addressBlock;
  final int Function(int max) _randomInt;

  String? _code;
  int _expiresAtMs = 0;
  int _wrongForCode = 0;

  /// 每个地址最近几次猜错的时间（毫秒），用来算「连错 5 次之后一分钟内不受理」。
  final Map<String, List<int>> _wrongAt = <String, List<int>>{};

  /// 签发一个新的配对码。同一时间只有一个：再发一个，前一个就作废。
  String issue({required int nowMs}) {
    _code = (_randomInt(900000) + 100000).toString();
    _expiresAtMs = nowMs + validity.inMilliseconds;
    _wrongForCode = 0;
    return _code!;
  }

  /// 现在有没有一个没过期的码。
  bool hasOutstanding({required int nowMs}) =>
      _code != null && nowMs < _expiresAtMs;

  /// 有效期到什么时候（毫秒时间戳）；没有码时为 null。
  int? get expiresAtMs => _code == null ? null : _expiresAtMs;

  /// 作废当前的码（设置卡上点了「取消」，或者服务停了）。
  void clear() {
    _code = null;
    _expiresAtMs = 0;
    _wrongForCode = 0;
  }

  /// 核对浏览器报上来的码。对了就把它作废（一个码只能用一次）。
  PairingOutcome verify({
    required String code,
    required String address,
    required int nowMs,
  }) {
    if (_addressBlocked(address, nowMs)) return PairingOutcome.blocked;

    final expected = _code;
    if (expected == null || nowMs >= _expiresAtMs) {
      // 过期的码顺手清掉，别让 hasOutstanding 之外的地方再把它当真的。
      clear();
      return PairingOutcome.rejected;
    }
    if (code != expected) {
      _wrongForCode++;
      (_wrongAt[address] ??= <int>[]).add(nowMs);
      if (_wrongForCode >= maxWrongPerCode) clear();
      return PairingOutcome.rejected;
    }
    clear();
    _wrongAt.remove(address);
    return PairingOutcome.ok;
  }

  bool _addressBlocked(String address, int nowMs) {
    final times = _wrongAt[address];
    if (times == null) return false;
    final cutoff = nowMs - addressBlock.inMilliseconds;
    times.removeWhere((t) => t < cutoff);
    if (times.isEmpty) {
      _wrongAt.remove(address);
      return false;
    }
    return times.length >= maxWrongPerAddress;
  }
}
