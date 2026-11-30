/* core/src/ffi/crash_record.h
 * §7.4「崩溃」的核心一半：逃出 handler 的未知异常（非 std::exception
 * 的那种）不能让它穿过 C ABI——那是未定义行为，进程多半直接死，Dart
 * 侧连错误信封都收不到。yx_call 里兜住的那一刻在这里落一份记录：
 * <dataDir>\crash\core-*.txt，然后由调用处回 internal 错误信封。App
 * 活着，用户下次启动会看到「上次似乎异常退出了」的引导——Dart 的
 * previousCrashes 认 core- 前缀，和它自己写的 flutter-*.txt 同一条管道。
 *
 * 记录格式对齐 Dart 侧 CrashLog（app/lib/features/settings/diagnostics.dart）
 * 写的 flutter-*.txt：time/kind/error 三要素。少 stack——C++ 在
 * catch(...) 里拿不到可用的回溯，不硬造。
 *
 * 边界要说清：这里兜的是**会 unwind 的异常**（未知异常类型）。
 * 硬崩（访问违规 / 栈溢出那类 SEH）不走 unwind，GCC 也不会把它转成
 * C++ 异常——那些仍然带走进程，属于系统级 minidump / WER 的领域，
 * 本项目的应对是 Dart 侧 CrashLog 把善后交给下次启动。
 */
#ifndef YINXIA_FFI_CRASH_RECORD_H
#define YINXIA_FFI_CRASH_RECORD_H

#include <string>

namespace yinxia::core::ffi {

/// 往 [dataDir]\crash\ 写一份崩溃记录。[dataDir] 为空（":memory:" 那种
/// 测试用法）不写；目录不存在会建。留 10 份封顶（和 Dart 的 CrashLog.keep
/// 一致），超了不写——只停不删比"删最旧"少一个能出错的操作，崩溃路径
/// 上尤甚。绝不抛：兜底自己炸了就是套娃。
void writeCrashRecord(const std::string& dataDir, const std::string& method,
                      const std::string& what);

} // namespace yinxia::core::ffi

#endif /* YINXIA_FFI_CRASH_RECORD_H */
