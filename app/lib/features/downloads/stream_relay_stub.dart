// 网页端占位：直接返回原始播放地址。
library;

import '../../core/net/proxy.dart';

class StreamRelay {
  StreamRelay({ProxySettings Function()? proxySettings});

  Future<String> wrap(
    String url, {
    bool useProxy = false,
    bool chunked = false,
    Map<String, String> headers = const {},
  }) async =>
      url;

  Future<void> close() async {}
}
