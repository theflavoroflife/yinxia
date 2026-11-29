#pragma once
#include "yx/context.h"
#include "util/json.h"

namespace yinxia::core::ffi {

// design.md §4.2 的 transcode.* 三个方法（M6）。实现在 transcode/job_manager.h，
// 这里只做 JSON ↔ Options / JobInfo 的翻译。
Json handleTranscodeStart(CoreContext& ctx, const Json& args);
Json handleTranscodeCancel(CoreContext& ctx, const Json& args);
Json handleTranscodeList(CoreContext& ctx, const Json& args);

} // namespace yinxia::core::ffi
