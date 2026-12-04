// design.md §15：业务代码访问核心的唯一入口。
//
// 这一层只做四件事，别的都不做：
//   1. 加载共享库、yx_init / yx_shutdown 的生命周期；
//   2. 把 yx_call 的 `{ok,data}` / `{ok,error}` 信封拆开，错误变成 CoreException；
//   3. 把 C 回调来的事件变成一条 broadcast Stream；
//   4. 把所有 native 调用串行化。
// 领域语义（"查曲目"、"建歌单"）属于 features/*/data 下的 Repository。
import 'dart:async';
import 'dart:convert';
import 'dart:ffi' as ffi;

import 'package:ffi/ffi.dart';

import 'bindings.dart';
import 'core_envelope.dart';
import 'library_loader.dart';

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

/// 所有业务代码访问核心的唯一入口。
class CoreClient {
  CoreClient._(this._ctx, this._bindings, this._callable, this._events);

  final ffi.Pointer<YxCtx> _ctx;
  final YinxiaCoreBindings _bindings;
  final ffi.NativeCallable<YxEventFn> _callable;
  final StreamController<CoreEvent> _events;
  bool _closed = false;

  /// 核心推来的事件流（§4.3）。broadcast：多个 Repository 各自订阅自己关心的
  /// type。订阅之前发生的事件收不到——这是 broadcast 的语义，也是我们要的：
  /// 没人在听的进度事件没有补发的意义。
  Stream<CoreEvent> get events => _events.stream;

  /// 打开核心。
  ///
  /// [dataDir] 对应 §5.4 的数据目录（库、封面缓存都落在它下面）。
  /// [dbPath] 只在测试里用（传 `:memory:`），生产留空走 `<dataDir>/yinxia.db`。
  /// [libraryPath] 覆盖共享库位置，见 library_loader.dart。
  /// [logDir] 核心日志目录（§8.1 的 `<dataDir>/logs`）。**留空 = 核心完全不写
  /// 日志**——核心默认不往宿主进程的磁盘上写东西，要日志就得明说。
  /// [logLevel] `trace`/`debug`/`info`/`warn`/`error`/`off`，默认 `info`。
  static Future<CoreClient> init({
    required String dataDir,
    String? dbPath,
    String? libraryPath,
    String? logDir,
    String? logLevel,
  }) async {
    final bindings = YinxiaCoreBindings(openCoreLibrary(overridePath: libraryPath));

    // ABI 对不上就别往下走了：yx_call 的信封格式、方法表、事件形状全都可能
    // 变过，硬跑下去只会在某个具体方法上给出莫名其妙的错误。
    final abi = bindings.yxAbiVersion();
    if (abi != kExpectedAbiVersion) {
      throw CoreException(
        CoreErrorCodes.unsupported,
        '核心库 ABI 版本是 $abi，本 App 需要 $kExpectedAbiVersion。'
        '多半是 dll/so 和 Dart 代码来自不同的构建。',
      );
    }

    final events = StreamController<CoreEvent>.broadcast();

    // 回调必须是 NativeCallable.listener：核心的 scan-worker 等线程会直接调它，
    // 而 Pointer.fromFunction 要求回调在 Dart 自己的线程上同步执行。listener
    // 把调用 post 回本 isolate 的事件循环，所以下面这个闭包跑起来的时候，
    // 核心那边的调用栈已经返回了——event_json 因此是**转移所有权**的，用完
    // 必须还（契约写在 yx/ffi.h 的 yx_event_fn 上）。
    void onEvent(ffi.Pointer<ffi.Char> jsonPtr, ffi.Pointer<ffi.Void> userData) {
      try {
        if (jsonPtr == ffi.nullptr) return;
        final raw = jsonPtr.cast<Utf8>().toDartString();
        final decoded = jsonDecode(raw) as Map<String, dynamic>;
        final type = decoded['type'];
        if (type is! String) return; // 核心保证塞了 type；真没有就当这条不存在
        if (!events.isClosed) events.add(CoreEvent(type, decoded));
      } catch (e, st) {
        // 一条事件解析失败不该掐掉整条流：后面的 scan.done 还得送达。
        if (!events.isClosed) events.addError(e, st);
      } finally {
        if (jsonPtr != ffi.nullptr) bindings.yxStringFree(jsonPtr);
      }
    }

    final callable = ffi.NativeCallable<YxEventFn>.listener(onEvent);

    final pathsPtr = jsonEncode({
      'dataDir': dataDir,
      if (dbPath != null) 'dbPath': dbPath,
      // 不传 logDir 核心就一行日志都不写，所以这里不替调用方兜底成
      // `<dataDir>/logs`——要不要在用户磁盘上留文件是 App 的决定，不是这一层的。
      if (logDir != null) 'logDir': logDir,
      if (logLevel != null) 'logLevel': logLevel,
    }).toNativeUtf8();
    final errPtr = calloc<ffi.Pointer<ffi.Char>>();
    try {
      final ctx = bindings.yxInit(
        pathsPtr.cast(),
        callable.nativeFunction,
        ffi.nullptr,
        errPtr,
      );
      if (ctx == ffi.nullptr) {
        // err 是核心 malloc 出来的，拿到内容之后要还回去。
        var message = 'unknown init error';
        if (errPtr.value != ffi.nullptr) {
          message = errPtr.value.cast<Utf8>().toDartString();
          bindings.yxStringFree(errPtr.value);
        }
        callable.close();
        await events.close();
        // yx_init 失败时核心抛的也是 "code: message" 形状（见 ffi_api.cpp），
        // 但它没走 extractErrorCode，所以这里不去猜码，统一记成 internal。
        throw CoreException(CoreErrorCodes.internal, message);
      }
      return CoreClient._(ctx, bindings, callable, events);
    } finally {
      calloc.free(pathsPtr);
      calloc.free(errPtr);
    }
  }

  /// 调一个 §4.2 的方法。方法名用 CoreMethods 里的常量，别写字面量。
  ///
  /// 返回信封里的 `data` 对象；核心报错时抛 [CoreException]。
  Future<Map<String, dynamic>> call(
    String method, [
    Map<String, dynamic> args = const {},
  ]) {
    return _serialized(() {
      if (_closed) {
        throw StateError('CoreClient 已 dispose，不能再调用 $method');
      }
      final methodPtr = method.toNativeUtf8();
      final argsPtr = jsonEncode(args).toNativeUtf8();
      try {
        final resultPtr = _bindings.yxCall(_ctx, methodPtr.cast(), argsPtr.cast());
        if (resultPtr == ffi.nullptr) {
          // 只有 dupCString 的 malloc 失败才会走到这里。
          throw CoreException(CoreErrorCodes.internal, 'yx_call returned null');
        }
        final String raw;
        try {
          raw = resultPtr.cast<Utf8>().toDartString();
        } finally {
          _bindings.yxStringFree(resultPtr);
        }
        return unwrapEnvelope(raw);
      } finally {
        calloc.free(methodPtr);
        calloc.free(argsPtr);
      }
    });
  }

  /// 关闭核心。按 §4.5 的顺序来：先让扫描停下，再 yx_shutdown。
  ///
  /// 不先取消的话 yx_shutdown 里的 join 会一直等到整次扫描跑完——用户点了
  /// 退出，窗口却卡着不动几十秒。
  Future<void> dispose({
    Duration scanDrainTimeout = const Duration(seconds: 5),
  }) async {
    if (_closed) return;
    try {
      await _cancelRunningScan(scanDrainTimeout);
    } on Object {
      // 关闭路径上任何失败都不该挡住 yx_shutdown：扫描没停干净最多是
      // 多等一会儿，而不 shutdown 会漏掉整个核心。
    }

    await _serialized(() {
      if (_closed) return;
      _closed = true;
      // 顺序要紧：先 shutdown（期间核心可能还在发最后几条事件，回调必须有效），
      // 再 close 回调，最后关流。
      _bindings.yxShutdown(_ctx);
      _callable.close();
    });
    await _events.close();
  }

  Future<void> _cancelRunningScan(Duration timeout) async {
    final status = await call('library.scan.status');
    if (status['running'] != true) return;
    await call('library.scan.cancel');

    final deadline = DateTime.now().add(timeout);
    while (DateTime.now().isBefore(deadline)) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
      final s = await call('library.scan.status');
      if (s['running'] != true) return;
    }
    // 超时就直接往下走：yx_shutdown 还是会 join，只是会多等。
  }

  // 串行队列：同一时刻只有一个 yx_call 在执行。核心内部自己做多线程
  // （§4.5），上层并发调进去只会在 dispatch 的那把粗锁上排队，还白白多占
  // 几个 Dart 的 native 调用槽。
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
}
