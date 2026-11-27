// 按 docs/design.md §15 落地：业务代码只应该依赖 CoreClient，
// 不直接碰 ffigen 生成的原始绑定（bindings.g.dart，尚未生成，见下方 TODO）。
import 'dart:async';
import 'dart:convert';
import 'dart:ffi' as ffi;
import 'package:ffi/ffi.dart';

// TODO（M1）：先跑 `dart run ffigen` 生成 bindings.g.dart（对应 core/include/yx/ffi.h），
// 再把下面这行换成真正的 import。在那之前本文件无法编译，这是预期的、未完成状态。
// import 'bindings.g.dart' as native;

/// 核心返回的统一错误，对应 design.md §4.4 的错误码表。
class CoreException implements Exception {
  final String code;
  final String message;
  CoreException(this.code, this.message);
  @override
  String toString() => 'CoreException(' + code + '): ' + message;
}

/// 单条核心事件（见 design.md §4.3）。
class CoreEvent {
  final String type;
  final Map<String, dynamic> payload;
  CoreEvent(this.type, this.payload);
}

/// 所有业务代码访问核心的唯一入口。
/// 完整实现见 docs/design.md §15；本文件是尚待接入真实 ffigen 绑定的骨架占位。
class CoreClient {
  // 事件回调必须用 NativeCallable.listener（而非 fromFunction）：
  // 核心可能从任意线程调用，listener 保证回调被安全 post 回当前 isolate 的事件循环。
  final _eventsController = StreamController<CoreEvent>.broadcast();
  Stream<CoreEvent> get events => _eventsController.stream;

  // 简单的串行队列：保证同一时刻只有一次 native 调用在途
  // （核心内部自己做多线程，不需要上层并发调用 yx_call）。
  Future<void> _lock = Future.value();
  Future<T> _serialized<T>(FutureOr<T> Function() body) {
    final previous = _lock;
    final completer = Completer<T>();
    _lock = previous.then((_) async {
      try {
        completer.complete(await body());
      } catch (e, st) {
        completer.completeError(e, st);
      }
    });
    return completer.future;
  }

  static Future<CoreClient> init({required String dataDir}) async {
    throw UnimplementedError(
      'M1 TODO: 生成 bindings.g.dart 后按 design.md §15 填入 yx_init 调用',
    );
  }

  Future<Map<String, dynamic>> call(String method, Map<String, dynamic> args) {
    throw UnimplementedError(
      'M1 TODO: 按 design.md §15 填入 yx_call 封装（含 ok/data/error 信封解析）',
    );
  }

  Future<void> dispose() async {
    await _eventsController.close();
  }
}
