#pragma once
#include <string>
#include <string_view>

namespace yinxia::db {

// design.md §5.3 分数索引：歌单排序用 base62 字符串（'0'-'9','A'-'Z','a'-'z'）而非
// 连续整数，避免两端同时拖动导致整表重排冲突。字符集按 ASCII 升序排列，
// 因此可以直接用字典序（SQLite 的默认 BINARY collation）比较。
//
// 不变式：对任意调用，返回的 key 满足 prev < key < next（空串表示无边界）。

// 在 last 之后追加一个更大的 key。last 为空表示列表为空。
std::string keyAfter(std::string_view last);

// 在 first 之前插入一个更小的 key。first 为空表示列表为空。
std::string keyBefore(std::string_view first);

// 在 a、b 之间取一个 key。a/b 任一为空视为无边界（退化为 keyBefore/keyAfter）。
// 要求 a < b，否则抛 std::invalid_argument。
std::string keyBetween(std::string_view a, std::string_view b);

} // namespace yinxia::db
