// 播放地址的网页那一支（design.md §23.4、§23.2）：就是网页服务的 `/api/audio/{id}`。
//
// 地址按「页面是从哪台电脑的哪个端口打开的」拼——网页和接口由同一个服务发，所以
// 取 Uri.base 的协议 / 主机 / 端口就够了（apiUri）。不在这里查曲目在不在库里：
// 不在了服务回 404 / 410，`<audio>` 那边收到的是「放不了」，走 HtmlAudioBackend
// 的 errors（界面提示 + 下一首）。
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/web/web_core_client.dart' show apiUri;

typedef TrackPrefetcher = ({
  Future<void> Function(String trackId) prefetch,
  void Function() cancel,
});

final trackPathResolverProvider =
    Provider<Future<String?> Function(String trackId, {bool interactive})>(
        (ref) {
  return (trackId, {bool interactive = true}) async => apiUri(
        Uri.base,
        'api/audio/${Uri.encodeComponent(trackId)}',
      ).toString();
});

/// 网页服务模式下缺省空操作；静态云端模式在 web_main.dart 里 override 成
/// 后台写入 BrowserAudioCache 的下一首预缓存实现。
final trackPrefetcherProvider = Provider<TrackPrefetcher>(
  (ref) => (prefetch: (_) async {}, cancel: () {}),
);

/// 网页端纯本地离线可播探测（默认返回 false，连败 5 首后直接停下提示）。
final trackOfflinePlayableProvider =
    Provider<Future<bool> Function(String trackId)>(
  (ref) => (_) async => false,
);

/// 网页端暂不绕过省流副本（默认返回 false）。
final trackVariantBypassProvider = Provider<bool Function(String trackId)>(
  (ref) => (_) => false,
);
