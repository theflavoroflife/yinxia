#pragma once
#include <string>

#include <nlohmann/json.hpp>

namespace yinxia {
// 全核心统一用这个别名，不直接在业务代码里写 nlohmann::json，
// 便于将来换 JSON 库时只改这一个文件（design.md §14.8）。
using Json = nlohmann::json;

/// 往外交的 JSON（FFI 信封、事件、NDJSON、sidecar）一律走这个而不是裸 dump()。
/// 字符串里混进非 UTF-8 字节的路子不少：按字节截断的 ffmpeg 输出、Windows
/// 的 GBK 系统错误文本、文件名里的坏编码。严格模式的 dump 碰上就抛
/// type_error.316，在 worker 线程或 C ABI 边界上那就是 std::terminate。
/// 坏字节换成 U+FFFD，消息照样送得出去。
inline std::string dumpJson(const Json& j, int indent = -1) {
  return j.dump(indent, ' ', false, Json::error_handler_t::replace);
}
} // namespace yinxia
