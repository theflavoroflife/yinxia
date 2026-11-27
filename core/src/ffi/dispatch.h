#pragma once
#include <string_view>
#include "yx/context.h"
#include "util/json.h"

namespace yinxia::core::ffi {

// design.md §14.1：method 名字符串 -> handler 的查找表。
// 新增一个 FFI 方法时只需要在 dispatch.cpp 里给 methodTable() 加一行映射，
// 不改 ffi_api.cpp，也不改这个函数签名。
// 找不到方法或 handler 内部出错都直接抛异常，由 ffi_api.cpp 统一捕获转成
// {"ok":false,"error":{...}} 信封。
Json dispatch(CoreContext& ctx, std::string_view method, const Json& args);

} // namespace yinxia::core::ffi
