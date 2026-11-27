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
 */
typedef void (*yx_event_fn)(const char* event_json, void* user_data);

int32_t yx_abi_version(void);

/* paths_json 形如 {"dataDir": "..."}；失败返回 NULL 并把错误信息写入 *err
 * （*err 需要调用方用 yx_string_free 释放）。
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
