// ThrottledSourceHttpClient（§6.4 的合规层 / FR-2.5）用假时钟 + 可注入
// 睡眠来测：限速必须能被**断言**出来，真睡一秒的用例是在浪费时间还测
// 不了边界。
import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:yinxia/features/discover/data/source_http.dart';
import 'package:yinxia/features/discover/data/throttled_http.dart';

/// 假时钟：sleep 直接拨表并记账。real 的 1 秒在用例里是 0 毫秒。
class FakeClock {
  int ms = 1000000;
  final sleeps = <Duration>[];
  int now() => ms;
  Future<void> sleep(Duration d) async {
    sleeps.add(d);
    ms += d.inMilliseconds;
  }
}

/// 记录每次请求**到达时刻**（按假时钟）的假源端。
class RecordingHttp implements SourceHttpClient {
  RecordingHttp(this._clock);
  final FakeClock _clock;
  final arrivalMs = <int>[];
  final urls = <Uri>[];

  @override
  Future<SourceHttpResponse> get(Uri url, {Map<String, String>? headers}) async {
    urls.add(url);
    arrivalMs.add(_clock.now());
    return const SourceHttpResponse(status: 200, body: '{}');
  }
}

/// 每次请求都挂起、由用例手动放行的假源端——测并发闸门用。
class GatedHttp implements SourceHttpClient {
  final calls = <Uri>[];
  final pending = <Completer<SourceHttpResponse>>[];

  @override
  Future<SourceHttpResponse> get(Uri url, {Map<String, String>? headers}) {
    calls.add(url);
    final c = Completer<SourceHttpResponse>();
    pending.add(c);
    return c.future;
  }

  /// 放行最老的一条挂起请求。
  void releaseOne([int status = 200]) {
    pending.removeAt(0).complete(SourceHttpResponse(status: status, body: ''));
  }
}

ThrottledSourceHttpClient makeClient(
  SourceHttpClient inner,
  FakeClock clock, {
  int retries = 1,
}) =>
    ThrottledSourceHttpClient(
      inner,
      sleep: clock.sleep,
      nowMs: clock.now,
      retries: retries,
    );

void main() {
  group('ThrottledSourceHttpClient spacing', () {
    test('two sequential requests start at least 1s apart', () async {
      final clock = FakeClock();
      final inner = RecordingHttp(clock);
      final client = makeClient(inner, clock);

      await client.get(Uri.parse('https://x/1'));
      await client.get(Uri.parse('https://x/2'));

      expect(inner.arrivalMs, hasLength(2));
      expect(inner.arrivalMs[1] - inner.arrivalMs[0],
          greaterThanOrEqualTo(1000));
    });

    test('the delay is slept, not skipped', () async {
      final clock = FakeClock();
      final inner = RecordingHttp(clock);
      final client = makeClient(inner, clock);

      await client.get(Uri.parse('https://x/1'));
      await client.get(Uri.parse('https://x/2'));

      // 第二次请求前面睡了整整 1 秒的假时间。
      expect(clock.sleeps, isNotEmpty);
      expect(clock.sleeps.any((d) => d.inMilliseconds >= 1000), isTrue);
    });

    test('a burst of five still lands on distinct seconds', () async {
      final clock = FakeClock();
      final inner = RecordingHttp(clock);
      final client = makeClient(inner, clock);

      for (var i = 0; i < 5; i++) {
        await client.get(Uri.parse('https://x/$i'));
      }
      final sorted = inner.arrivalMs.toList()..sort();
      for (var i = 1; i < sorted.length; i++) {
        expect(sorted[i] - sorted[i - 1], greaterThanOrEqualTo(1000));
      }
    });
  });

  group('ThrottledSourceHttpClient concurrency', () {
    test('at most two requests are in flight; the third waits for a release',
        () async {
      final clock = FakeClock();
      final inner = GatedHttp();
      final client = makeClient(inner, clock);

      final outcomes = <Future<SourceHttpResponse>>[
        client.get(Uri.parse('https://x/1')),
        client.get(Uri.parse('https://x/2')),
        client.get(Uri.parse('https://x/3')),
      ];
      // 让微任务队列走完：前两个拿到并发槽、挂起在假源端里。
      await Future<void>.delayed(Duration.zero);

      expect(inner.calls, hasLength(2));
      inner.releaseOne();
      await Future<void>.delayed(Duration.zero);
      // 第一个结束腾出的槽立刻被第三个补上。
      expect(inner.calls, hasLength(3));
      inner.releaseOne();
      inner.releaseOne();
      await Future.wait(outcomes);
    });
  });

  group('ThrottledSourceHttpClient retries', () {
    test('a network error is retried once and then surfaces', () async {
      final clock = FakeClock();
      var calls = 0;
      final inner = _ThrowingHttp(() {
        calls++;
        throw const SourceHttpException('连接被拒');
      });
      final client = makeClient(inner, clock);

      await expectLater(
        client.get(Uri.parse('https://x/1')),
        throwsA(isA<SourceHttpException>()),
      );
      expect(calls, 2);
      // 一跳指数退避 = 1×retryDelay。
      expect(clock.sleeps.map((d) => d.inMilliseconds), contains(1000));
    });

    test('a 5xx is retried and can succeed on the second attempt', () async {
      final clock = FakeClock();
      var calls = 0;
      final inner = _SequenceHttp(() => calls++ == 0
          ? const SourceHttpResponse(status: 503, body: '')
          : const SourceHttpResponse(status: 200, body: 'ok'));
      final client = makeClient(inner, clock);

      final r = await client.get(Uri.parse('https://x/1'));
      expect(r.status, 200);
      expect(r.body, 'ok');
      expect(calls, 2);
    });

    test('a 429 is returned as-is, never retried', () async {
      // 配额已经烧完了，重试只会烧得更快（§6.4 / FR-2.5 的立场）。
      final clock = FakeClock();
      var calls = 0;
      final inner = _SequenceHttp(() {
        calls++;
        return const SourceHttpResponse(status: 429, body: '');
      });
      final client = makeClient(inner, clock);

      final r = await client.get(Uri.parse('https://x/1'));
      expect(r.status, 429);
      expect(calls, 1);
      expect(clock.sleeps, isEmpty);
    });

    test('a plain 404 is returned as-is too', () async {
      final clock = FakeClock();
      var calls = 0;
      final inner = _SequenceHttp(() {
        calls++;
        return const SourceHttpResponse(status: 404, body: '');
      });
      final client = makeClient(inner, clock);

      final r = await client.get(Uri.parse('https://x/1'));
      expect(r.status, 404);
      expect(calls, 1);
      expect(clock.sleeps, isEmpty);
    });
  });
}

class _ThrowingHttp implements SourceHttpClient {
  _ThrowingHttp(this._onGet);
  final void Function() _onGet;

  @override
  Future<SourceHttpResponse> get(Uri url, {Map<String, String>? headers}) async {
    _onGet();
    return const SourceHttpResponse(status: 0, body: '');
  }
}

class _SequenceHttp implements SourceHttpClient {
  _SequenceHttp(this._next);
  final SourceHttpResponse Function() _next;

  @override
  Future<SourceHttpResponse> get(Uri url, {Map<String, String>? headers}) async =>
      _next();
}
