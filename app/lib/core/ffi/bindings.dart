// core/include/yx/ffi.h 的 Dart 映射，一一对应，不多不少。
//
// 为什么是**手写**而不是 design.md §15 原本写的 `dart run ffigen`：
//   - ffi.h 一共 5 个导出符号、1 个函数指针 typedef、1 个 opaque struct，而且
//     头文件自己就写明了"新增能力一律通过 yx_call 的 method 字符串扩展，不新增
//     导出符号"——这个边界是**冻结**的，不会随功能增长而变化。
//   - ffigen 要跑起来得装 LLVM/libclang。为了 40 行绑定让每个贡献者（和 CI）
//     都背一个几百 MB 的本机依赖，不划算。
// 代价是这份文件和 ffi.h 之间靠人工保持一致。仓库里保留了 app/ffigen.yaml，
// 想核对的时候装上 LLVM 跑一遍 `dart run ffigen` 再 diff 即可——下面的类名和
// 成员名就是照 ffigen 的默认命名写的，为的就是让那个 diff 干净。
import 'dart:ffi' as ffi;

/// `yx_ctx`：对外 opaque，真正的定义在 core/src/ffi/ffi_api.cpp 里。
/// Dart 侧只持有指针、不解引用。
final class YxCtx extends ffi.Opaque {}

/// `yx_event_fn`：`void (*)(const char* event_json, void* user_data)`。
typedef YxEventFn = ffi.Void Function(
  ffi.Pointer<ffi.Char> eventJson,
  ffi.Pointer<ffi.Void> userData,
);

/// `YxEventFn` 的 Dart 侧签名（`NativeCallable` 的类型参数要用这个）。
typedef YxEventFnDart = void Function(
  ffi.Pointer<ffi.Char> eventJson,
  ffi.Pointer<ffi.Void> userData,
);

/// 已加载的核心共享库。符号在构造时一次性解析完：少一个符号就立刻抛
/// `ArgumentError`，而不是等到第一次调用才炸——那时候堆栈里只剩 UI 代码，
/// 根本看不出是库版本不对。
class YinxiaCoreBindings {
  YinxiaCoreBindings(ffi.DynamicLibrary library)
      : yxAbiVersion = library
            .lookupFunction<ffi.Int32 Function(), int Function()>('yx_abi_version'),
        yxInit = library.lookupFunction<
            ffi.Pointer<YxCtx> Function(
              ffi.Pointer<ffi.Char>,
              ffi.Pointer<ffi.NativeFunction<YxEventFn>>,
              ffi.Pointer<ffi.Void>,
              ffi.Pointer<ffi.Pointer<ffi.Char>>,
            ),
            ffi.Pointer<YxCtx> Function(
              ffi.Pointer<ffi.Char>,
              ffi.Pointer<ffi.NativeFunction<YxEventFn>>,
              ffi.Pointer<ffi.Void>,
              ffi.Pointer<ffi.Pointer<ffi.Char>>,
            )>('yx_init'),
        yxShutdown = library.lookupFunction<
            ffi.Void Function(ffi.Pointer<YxCtx>),
            void Function(ffi.Pointer<YxCtx>)>('yx_shutdown'),
        yxCall = library.lookupFunction<
            ffi.Pointer<ffi.Char> Function(
              ffi.Pointer<YxCtx>,
              ffi.Pointer<ffi.Char>,
              ffi.Pointer<ffi.Char>,
            ),
            ffi.Pointer<ffi.Char> Function(
              ffi.Pointer<YxCtx>,
              ffi.Pointer<ffi.Char>,
              ffi.Pointer<ffi.Char>,
            )>('yx_call'),
        yxStringFree = library.lookupFunction<
            ffi.Void Function(ffi.Pointer<ffi.Char>),
            void Function(ffi.Pointer<ffi.Char>)>('yx_string_free');

  /// `int32_t yx_abi_version(void)`
  final int Function() yxAbiVersion;

  /// `yx_ctx* yx_init(const char* paths_json, yx_event_fn, void* user_data, char** err)`
  ///
  /// 失败返回 `nullptr`，并把错误信息写进 `err`——那块内存归调用方，
  /// 必须用 [yxStringFree] 还回去。
  final ffi.Pointer<YxCtx> Function(
    ffi.Pointer<ffi.Char> pathsJson,
    ffi.Pointer<ffi.NativeFunction<YxEventFn>> onEvent,
    ffi.Pointer<ffi.Void> userData,
    ffi.Pointer<ffi.Pointer<ffi.Char>> err,
  ) yxInit;

  /// `void yx_shutdown(yx_ctx*)`
  ///
  /// 会 join 核心的后台线程（扫描等），所以**可能阻塞几百毫秒**。
  final void Function(ffi.Pointer<YxCtx> ctx) yxShutdown;

  /// `char* yx_call(yx_ctx*, const char* method, const char* args_json)`
  ///
  /// 返回堆上的 C 字符串（§4.4 的 `{ok,data}` / `{ok,error}` 信封），
  /// 调用方必须用 [yxStringFree] 释放。
  final ffi.Pointer<ffi.Char> Function(
    ffi.Pointer<YxCtx> ctx,
    ffi.Pointer<ffi.Char> method,
    ffi.Pointer<ffi.Char> argsJson,
  ) yxCall;

  /// `void yx_string_free(char*)`
  final void Function(ffi.Pointer<ffi.Char> s) yxStringFree;
}

/// 本 Dart 侧编译期认得的 ABI 版本，必须和 `YX_ABI_VERSION` 一致。
/// 加载到不匹配的库时 [YinxiaCoreBindings] 的使用方要自己拒绝，见 CoreClient.init。
const int kExpectedAbiVersion = 1;
