#pragma once
#include <optional>
#include <string>
#include <string_view>

namespace yinxia::util {

// Base64（RFC 4648 §4 标准字母表，带填充）。投递箱同步用它把二进制塞进 JSON：
// .yxs 文件的内容走 FFI 的 `data` 字段、library.json 里的 salt / keyCheck 也是
// base64 文本（design.md §19.10.4 / §19.10.5）。FFI 边界上只有 JSON，这是最省事
// 的无歧义编码；解码严格——认不得的字符一律失败，不替对端的坏数据做猜测。
std::string base64Encode(std::string_view bytes);

// 长度不是 4 的倍数、含字母表以外的字符、填充位置不对都返回 nullopt。
std::optional<std::string> base64Decode(std::string_view text);

} // namespace yinxia::util
