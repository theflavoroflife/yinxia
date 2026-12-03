// design.md §19.4：按账号限制请求启动频率，限流响应按 Retry-After 重试。
import 'storage_provider.dart';

class StorageRateLimiter {
  StorageRateLimiter(double rate) : _spacing = (1000000 / rate).ceil();
  final int _spacing;
  final _clock = Stopwatch()..start();
  int _next = 0;

  Future<T> run<T>(Future<T> Function() request) async {
    for (var attempt = 0;; attempt++) {
      final now = _clock.elapsedMicroseconds;
      final at = _next > now ? _next : now;
      _next = at + _spacing;
      if (at > now) {
        await Future<void>.delayed(Duration(microseconds: at - now));
      }
      try {
        return await request();
      } on StorageException catch (error) {
        if (error.code != StorageErrorCode.rateLimited || attempt >= 5) rethrow;
        final delay = error.retryAfter ?? Duration(seconds: 1 << attempt);
        final resumeAt = _clock.elapsedMicroseconds + delay.inMicroseconds;
        if (_next < resumeAt) _next = resumeAt;
      }
    }
  }
}
