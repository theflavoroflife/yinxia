// §6.4 的合规层（FR-2.5）：所有对曲源的请求都从这里过——
//  · 相邻两次请求的**开始**至少隔 [minSpacing]（≤1 req/s）；
//  · 同时在途的请求最多 [maxConcurrent]（≤2）；
//  · 网络错误 / 5xx 重试 [retries] 次、指数退避；4xx（含 429）**不重试**——
//    对 429 重试只会让配额烧得更快。
//
// 包在任意 SourceHttpClient 外面。合规定位在传输层而不是 JamendoSource 里：
// 任何曲源实现（P1 的多源）都该被同一套闸门罩住，而不是各自记得。
//
// 时间与睡眠都可注入：限速是纯逻辑，只有用假时钟才能测出"两次请求真的
// 隔了一秒"，而不是在用例里真睡一秒。
library;

import 'dart:async';

import 'source_http.dart';

class ThrottledSourceHttpClient implements SourceHttpClient {
  ThrottledSourceHttpClient(
    this._inner, {
    Duration minSpacing = const Duration(seconds: 1),
    int maxConcurrent = 2,
    int retries = 1,
    Duration retryDelay = const Duration(seconds: 1),
    Future<void> Function(Duration)? sleep,
    int Function()? nowMs,
  })  : _minSpacingMs = minSpacing.inMilliseconds,
        _maxConcurrent = maxConcurrent,
        _retries = retries,
        _retryDelayMs = retryDelay.inMilliseconds,
        _sleep = sleep ?? _realSleep,
        _nowMs = nowMs ?? _realNow;

  static Future<void> _realSleep(Duration d) => Future<void>.delayed(d);
  static int _realNow() => DateTime.now().millisecondsSinceEpoch;

  final SourceHttpClient _inner;
  final int _minSpacingMs;
  final int _maxConcurrent;
  final int _retries;
  final int _retryDelayMs;
  final Future<void> Function(Duration) _sleep;
  final int Function() _nowMs;

  /// 在途请求数 + 等待队列（并发闸门）。单线程事件循环里没有竞态，
  /// 普通的计数器 + 补全器队列就够。
  int _inFlight = 0;
  final _waiters = <Completer<void>>[];

  /// 已被预约的下一个开始时刻（毫秒，-1 = 还没发过请求）。
  int _nextStartMs = -1;

  /// 开始时刻的串行链：两个并发请求的预约/等待按 FIFO 执行，开始时刻
  /// 才不会挤进同一毫秒。
  Future<void> _startChain = Future<void>.value();

  @override
  Future<SourceHttpResponse> get(Uri url, {Map<String, String>? headers}) async {
    var attempt = 0;
    while (true) {
      await _acquireSlot();
      SourceHttpResponse? response;
      Object? error;
      await _reserveStart();
      try {
        response = await _inner.get(url, headers: headers);
      } catch (e) {
        error = e;
      } finally {
        // 退避等待不占并发槽：那是在等，不是在传。
        _releaseSlot();
      }

      final retryable =
          error is SourceHttpException || (response != null && response.status >= 500);
      if (!retryable || attempt >= _retries) {
        if (error != null) throw error;
        return response!;
      }

      attempt++;
      // 指数退避：第 1 次重试等 1×retryDelay，第 2 次 2×……（§6.4 只要求
      // "重试 1 次、指数退避"，retries 留成参数是给将来网络更差的源用的。）
      final backoff = _retryDelayMs << (attempt - 1);
      await _sleep(Duration(milliseconds: backoff));
      // 走 while 的下一圈：重试同样过并发闸门和间距预约。
    }
  }

  /// 拿一个并发槽。有空位立刻过；没有就排队，谁释放谁补人（FIFO）。
  Future<void> _acquireSlot() {
    if (_inFlight < _maxConcurrent) {
      _inFlight++;
      return Future<void>.value();
    }
    final waiter = Completer<void>();
    _waiters.add(waiter);
    return waiter.future;
  }

  void _releaseSlot() {
    _inFlight--;
    while (_inFlight < _maxConcurrent && _waiters.isNotEmpty) {
      _inFlight++;
      _waiters.removeAt(0).complete();
    }
  }

  /// 预约本次请求的开始时刻，然后等它到点。预约是纯同步的（先到先占），
  /// 等待按 [_startChain] 串行——于是 A 预约 t0，B 只能约到 t0+spacing。
  Future<void> _reserveStart() {
    final now = _nowMs();
    final startAt = _nextStartMs < 0 || now > _nextStartMs ? now : _nextStartMs;
    _nextStartMs = startAt + _minSpacingMs;
    final ticket = _startChain = _startChain.then((_) async {
      final delayMs = startAt - _nowMs();
      if (delayMs > 0) {
        await _sleep(Duration(milliseconds: delayMs));
      }
    });
    return ticket;
  }
}
