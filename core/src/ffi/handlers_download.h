#pragma once
#include "yx/context.h"
#include "util/json.h"

namespace yinxia::core::ffi {

// design.md §4.2 的 download.* 六个方法（M5），外加一个方法表里没写、但
// §6.5/§8.2 的设置项落到核心侧必须有的 `download.configure`。实现在
// download/download_manager.h，这里只做 JSON ↔ DownloadRequest / DownloadRecord
// 的翻译。
Json handleDownloadEnqueue(CoreContext& ctx, const Json& args);
Json handleDownloadPause(CoreContext& ctx, const Json& args);
Json handleDownloadResume(CoreContext& ctx, const Json& args);
Json handleDownloadCancel(CoreContext& ctx, const Json& args);
Json handleDownloadRemove(CoreContext& ctx, const Json& args);
Json handleDownloadList(CoreContext& ctx, const Json& args);
Json handleDownloadConfigure(CoreContext& ctx, const Json& args);

} // namespace yinxia::core::ffi
