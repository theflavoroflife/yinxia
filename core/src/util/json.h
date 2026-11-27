#pragma once
#include <nlohmann/json.hpp>

namespace yinxia {
// 全核心统一用这个别名，不直接在业务代码里写 nlohmann::json，
// 便于将来换 JSON 库时只改这一个文件（design.md §14.8）。
using Json = nlohmann::json;
} // namespace yinxia
