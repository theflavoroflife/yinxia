// 在线流媒体本地回环中转的条件导出开关（design.md §23）：
// 桌面 / 移动端走 stream_relay_io.dart（解决 libmpv 不走应用代理及 B站 Referer 校验）；
// 网页端走 stream_relay_stub.dart 原样返回 URL。
export 'stream_relay_stub.dart' if (dart.library.io) 'stream_relay_io.dart';
