// design.md §14.1：实现 yx/ffi.h 的四个导出符号 + yx_abi_version。
// 这是核心对外的唯一 C ABI 边界，新增能力一律通过 yx_call 的 method 扩展，
// 不要在这里新增导出符号。
#include "yx/ffi.h"

#include <cstdlib>
#include <cstring>
#include <string>

#include "dispatch.h"
#include "yx/context.h"
#include "util/json.h"

using yinxia::Json;
using yinxia::core::CoreContext;

namespace {

char* dupCString(const std::string& s) {
  char* buf = static_cast<char*>(std::malloc(s.size() + 1));
  if (buf) std::memcpy(buf, s.c_str(), s.size() + 1);
  return buf;
}

// dispatch.cpp 抛出的 runtime_error 用 "code: message" 的约定拼接；
// 这里拆出前缀当 error.code，拆不出来就归为 "internal"。
std::string extractErrorCode(const std::string& what) {
  auto pos = what.find(':');
  return pos == std::string::npos ? "internal" : what.substr(0, pos);
}

} // namespace

// yx_ctx 对外是 opaque 指针，这里给出真正的定义：
// 持有 CoreContext（§14.1 的核心状态）+ 事件回调。
struct yx_ctx {
  CoreContext core;
  yx_event_fn onEvent = nullptr;
  void* userData = nullptr;
};

extern "C" int32_t yx_abi_version(void) { return YX_ABI_VERSION; }

extern "C" yx_ctx* yx_init(const char* paths_json, yx_event_fn on_event, void* user_data, char** err) {
  try {
    auto parsed = Json::parse(paths_json);
    auto* ctx = new yx_ctx();
    ctx->core.paths.dataDir = parsed.value("dataDir", std::string());
    ctx->onEvent = on_event;
    ctx->userData = user_data;
    // TODO：db 连接池 / 线程池 / EventBus 的初始化随 §14.2/§14.1 落地后补在这里。
    return ctx;
  } catch (const std::exception& e) {
    if (err) *err = dupCString(e.what());
    return nullptr;
  }
}

extern "C" void yx_shutdown(yx_ctx* ctx) { delete ctx; }

extern "C" char* yx_call(yx_ctx* ctx, const char* method, const char* args_json) {
  Json envelope;
  try {
    auto args = args_json ? Json::parse(args_json) : Json::object();
    auto data = yinxia::core::ffi::dispatch(ctx->core, method, args);
    envelope = {{"ok", true}, {"data", data}};
  } catch (const std::exception& e) {
    envelope = {{"ok", false},
                {"error", {{"code", extractErrorCode(e.what())}, {"message", e.what()}}}};
  }
  return dupCString(envelope.dump());
}

extern "C" void yx_string_free(char* s) { std::free(s); }
