// design.md §23.2 / §23.3：网页服务自己产生的几个错误码。
//
// 单独一个不碰 IO 的文件：发错误响应的 web_envelope.dart（dart:io）用它，浏览器
// 那一端（core/web/web_session.dart，按信封里的码分辨「配对码不对」和「错得太
// 多」）也要用它——那一端编成 WASM，import 不了 dart:io。
/// 网页服务自己产生的错误码（design.md §23.2、§23.3）。和核心的码
/// （CoreErrorCodes）不重名。
abstract final class WebErrorCodes {
  /// 请求体不是合法的 JSON 对象，或者缺了该有的字段。
  static const badRequest = 'bad_request';

  /// 没有会话、会话被解除了（401）。
  static const unauthorized = 'unauthorized';

  /// 改东西的请求来自别的网页（Origin 对不上，403）。
  static const forbidden = 'forbidden';

  /// 配对码不对、过期或作废（403）。
  static const pairingRejected = 'pairing_rejected';

  /// 这个地址刚才配对错得太多（429）。
  static const tooManyRequests = 'too_many_requests';

  /// 请求体太大（413）。
  static const tooLarge = 'too_large';

  /// 请求的 HTTP 方法不对（405）。
  static const methodNotAllowedHttp = 'http_method_not_allowed';

  /// 文件已经不在了（音频 410）。
  static const gone = 'gone';

  /// 上游（本机媒体代理、NAS / 网盘）读不到（502）。
  static const badGateway = 'bad_gateway';

  /// 服务内部出了错（500）。
  static const internal = 'internal';
}
