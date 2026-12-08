/* core/include/yx/ffi.h
 * 音匣（Yinxia）核心对外的唯一 C ABI 边界，详见 docs/design.md §4。
 * 新增能力一律通过 yx_call 的 method 字符串扩展，不新增导出符号。
 */
#ifndef YX_FFI_H
#define YX_FFI_H

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#define YX_ABI_VERSION 1

typedef struct yx_ctx yx_ctx;

/* 异步事件回调：event_json 的 "type" 字段示例见 design.md §4.3（scan.progress 等）。
 * 回调可能从核心内部任意工作线程触发，调用方必须自行做线程安全处理
 * （Dart 侧用 NativeCallable.listener，见 design.md §15）。
 *
 * **所有权：event_json 归回调所有**，用完必须 yx_string_free。
 * 这里不用"借出去、返回即失效"的常规写法，是因为唯一的真实消费者（Dart）
 * 必须异步处理这个回调——NativeCallable.listener 会把调用 post 回 Dart 的
 * 事件循环，等回调体真正跑起来时，核心这边的调用栈早就返回了。借用语义下
 * 那就是一个 use-after-free，而且因为 malloc 的内存大概率还没被复用，它会
 * 时灵时不灵。换成转移所有权，代价只是每个消费者多一行 free。
 */
typedef void (*yx_event_fn)(const char* event_json, void* user_data);

int32_t yx_abi_version(void);

/* paths_json 形如 {"dataDir": "..."}；失败返回 NULL 并把错误信息写入 *err
 * （*err 需要调用方用 yx_string_free 释放）。
 *
 * 可选键：
 *   "dbPath"   显式指定库文件；缺省是 <dataDir>/yinxia.db。可传 ":memory:"。
 *   "logDir"   日志目录。**不给就一行日志都不写**——核心是别人进程里的一个
 *              库，不该在没人要求的情况下往宿主的磁盘上留文件。
 *   "logLevel" trace/debug/info/warn/error/off，大小写不敏感，缺省 info。
 *
 * 非 Windows 平台上，yx_init 会把进程的 SIGPIPE 设成忽略（进程级、只设一次）：
 * 往已断开的连接里写入只该是一个错误，不该让宿主进程整个退出。原因见
 * src/ffi/ffi_api.cpp 里 yx_init 开头的注释。
 */
yx_ctx* yx_init(const char* paths_json, yx_event_fn on_event, void* user_data, char** err);

void yx_shutdown(yx_ctx* ctx);

/* 统一的 JSON-in/JSON-out 调用入口，method 对照 design.md §4.2 的方法表。
 * 返回值是堆上分配的 C 字符串，调用方必须用 yx_string_free 释放。
 */
char* yx_call(yx_ctx* ctx, const char* method, const char* args_json);

void yx_string_free(char* s);

#ifdef __cplusplus
}
#endif

#endif /* YX_FFI_H */
