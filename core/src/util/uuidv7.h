#pragma once
#include <string>

namespace yinxia::util {

// design.md §5.1：所有实体主键用 UUIDv7（时间有序，便于按插入顺序聚簇，
// 同时保持跨设备唯一）。返回 36 字符带连字符的小写十六进制形式。
std::string uuidv7();

} // namespace yinxia::util
