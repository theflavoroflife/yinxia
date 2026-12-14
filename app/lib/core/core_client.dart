// design.md §15：业务代码访问核心的入口——**接口**（design.md §23.4）。
//
// 这一层只有类型，不碰任何平台相关的东西（不 import dart:io / dart:ffi），所以
// 两个平台共用同一份：桌面上实现它的是 core/ffi/core_client.dart 的 FfiCoreClient
// （经 dart:ffi 调 libyinxia_core），网页上是 core/web/web_core_client.dart 的
// WebCoreClient（经 HTTP 调电脑上的网页服务）。接口只有三样：
//   1. events：核心推来的事件；
//   2. call：调一个 §4.2 的方法，返回信封里的 data，出错抛 CoreException；
//   3. dispose：关掉。
// 领域语义（"查曲目"、"建歌单"）属于 features/*/data 下的 Repository。
import 'dart:async';

/// 核心返回的统一错误，对应 design.md §4.4 的错误码表。
class CoreException implements Exception {
  CoreException(this.code, this.message);

  /// §4.4 的错误码。故意用 String 而不是 enum：核心以后加新码时，
  /// 旧版 Dart 代码应该原样透传，而不是在 enum 解析处崩掉。
  /// 判等用 [CoreErrorCodes] 里的常量。
  final String code;
  final String message;

  @override
  String toString() => 'CoreException($code): $message';
}

/// design.md §4.4 的错误码。UI 只需要区分 [noSpace] / [network] / [unsupported]
/// 三类给用户看的提示，其余一律上报日志。
abstract final class CoreErrorCodes {
  static const invalidArg = 'invalid_arg';
  static const notFound = 'not_found';
  static const ioError = 'io_error';
  static const dbError = 'db_error';
  static const busy = 'busy';
  static const cancelled = 'cancelled';
  static const unsupported = 'unsupported';
  static const network = 'network';
  static const noSpace = 'no_space';
  static const internal = 'internal';

  /// §4.4 的表里没有，是 dispatch.cpp 对"方法名不认识"用的码。
  /// 正常情况下见不到它——见到了就是 Dart 和核心的版本对不上。
  static const methodNotFound = 'method_not_found';

  /// design.md §19.10.6：投递箱文件解不开（密钥不对 / 字节被改过 / 作者或文件名
  /// 对不上）。调用方跳过这个文件，**不**推进该作者的游标。
  static const tampered = 'tampered';

  /// design.md §23.2：只有网页服务会发——浏览器要调的核心方法不在白名单里。
  /// 核心自己不产生这个码。
  static const methodNotAllowed = 'method_not_allowed';
}

/// 单条核心事件（见 design.md §4.3）。
class CoreEvent {
  CoreEvent(this.type, this.payload);

  /// `scan.progress` / `scan.done` / ...，常量见 CoreEvents。
  final String type;

  /// 事件的完整 JSON，**含** `type` 字段本身（核心是把 type 塞进 payload 发的）。
  final Map<String, dynamic> payload;

  @override
  String toString() => 'CoreEvent($type, $payload)';
}

/// 所有业务代码访问核心的唯一入口。桌面上是 FfiCoreClient，网页上是
/// WebCoreClient（design.md §23.4）；Repository 只认这个接口。
abstract class CoreClient {
  /// 核心推来的事件流（§4.3）。broadcast：多个 Repository 各自订阅自己关心的
  /// type。订阅之前发生的事件收不到——这是 broadcast 的语义，也是我们要的：
  /// 没人在听的进度事件没有补发的意义。
  Stream<CoreEvent> get events;

  /// 调一个 §4.2 的方法。方法名用 CoreMethods 里的常量，别写字面量。
  ///
  /// 返回信封里的 `data` 对象；核心报错时抛 [CoreException]。
  Future<Map<String, dynamic>> call(
    String method, [
    Map<String, dynamic> args = const {},
  ]);

  /// 关掉它。桌面上按 §4.5 的顺序关核心（先让扫描停下，再 yx_shutdown）；
  /// 网页上只是断开事件流。
  Future<void> dispose({
    Duration scanDrainTimeout = const Duration(seconds: 5),
  });
}
