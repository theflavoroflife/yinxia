#pragma once
#include <optional>
#include <string>
#include <string_view>

namespace yinxia::meta {

// design.md §6.1 的标题兜底顺序：
//   标签里的 TITLE → 文件名（去扩展名、去前导 "01." / "01 -"）→ 相对路径。
//
// 单独成一个模块是因为这条规则会被扫描和下载两条链路共用，而且它纯字符串处理、
// 不依赖 TagLib，可以在 TagLib vendor 进来之前就先跑起来。

// 从文件名里剥掉前导的音轨号。只认 1~3 位数字 + 分隔符（. - _ 或空格）的形状：
//   "01. Song"   -> "Song"
//   "01 - Song"  -> "Song"
//   "3_Song"     -> "Song"
//   "1984 Song"  -> 原样（四位数更可能是年份或歌名的一部分）
//   "01"         -> 原样（剥完就空了，那它本身就是标题）
std::string stripTrackNumberPrefix(std::string_view name);

// 相对路径 -> 兜底标题：取最后一段、去扩展名、去音轨号前缀。
// 剥到空（比如 ".mp3" 这种只有扩展名的文件名）就退回整条相对路径。
std::string titleFromPath(std::string_view relativePath);

// 标签标题为空/全是空白时走兜底。这是扫描流水线实际调用的入口。
std::string resolveTitle(const std::optional<std::string>& tagTitle,
                         std::string_view relativePath);

} // namespace yinxia::meta
