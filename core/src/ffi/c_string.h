#pragma once
#include <string>

namespace yinxia::core::ffi {

// 把 std::string 复制到一块 malloc 出来的、以 NUL 结尾的缓冲区里。
//
// 独立出来是因为**分配器必须和 yx_string_free 配对**：yx_string_free 就是
// std::free，所以这里只能用 std::malloc，不能用 new[]。yx_call 的返回值和
// yx_event_fn 的 event_json 都走这条路（见 yx/ffi.h 里关于所有权的说明），
// 两处各写一遍迟早会有一处换成 strdup 或 new[]，那是会在用户机器上崩的那种
// 不一致。
//
// 分配失败返回 nullptr——调用方（yx_call / EventBus::dispatch）各自决定怎么办。
char* dupCString(const std::string& s);

} // namespace yinxia::core::ffi
