#pragma once
// design.md §6.2 / §14.4 `encoding_fix`：修 TagLib 交上来的中文乱码标签。
//
// 乱码是怎么来的：ID3v2.3 的文本帧只有两种编码（ISO-8859-1 和 UTF-16），而 2000
// 年代的国产播放器/刻录软件往 ISO-8859-1 帧里直接塞 GBK 字节。TagLib 按规范把
// 它当 Latin-1 解码，于是每个字节变成 U+0080..U+00FF 的一个码点，`to8Bit(true)`
// 出来就是一串"看着像拉丁文乱码"的 UTF-8。同一个坑还有另一种变体：有人往
// Latin-1 帧里塞 UTF-8 字节，解出来就是经典的 "Ã¤" 系列 mojibake。
//
// 两种情况的还原第一步是一样的：把码点倒回字节（要求全部 ≤ 0xFF），再问这堆
// 字节到底是 UTF-8 还是 GBK。
//
// **宁可不修，不要修坏**：误判一次就会把正确的 "Mötörhead" / "ação" 变成一串
// 汉字，而漏修一次只是维持现状（用户还能手工改）。所以下面的判定条件全部偏保守，
// 具体见 .cpp 里每条 guard 的说明。
#include <string>
#include <string_view>

#include "meta/tag_reader.h"

namespace yinxia::meta {

// 单个字符串的修复。入参必须已经是 UTF-8（TagLib 的 to8Bit(true) 保证这一点）。
// 判定不成立时**原样返回**，调用方不需要区分"修过"和"没修过"。
std::string fixMojibake(std::string_view utf8);

// 判定会不会修改这个字符串。只给测试和诊断用，正常路径直接调 fixMojibake。
bool looksLikeMojibake(std::string_view utf8);

// 整组标签过一遍。逐字段独立判定：同一个文件里"专辑名是英文、曲名是 GBK"
// 完全正常，绑在一起判反而会互相拖累。
void fixTags(RawTags& tags);

// 把一个**外来文本文件**的原始字节转成 UTF-8（§6.2 歌词用：`.lrc` 是什么编码
// 写的都有）。和 fixMojibake 的立场相反——这里输入本来就不是 UTF-8 的概率很高，
// 总得给出一个结果：
//   1. 带 BOM 的按 BOM（UTF-8 / UTF-16LE / UTF-16BE）；
//   2. 无 BOM 且是合法 UTF-8 的原样返回；
//   3. 否则按 GBK 解。解不动的字节换成 U+FFFD，不放弃整个文件——一行歌词里
//      一个怪字，好过整首没歌词。
// Big5 / Shift-JIS 不认（会被当 GBK 解成别的字）：国内播放器生态里的 `.lrc`
// 绝大多数是 GBK 或 UTF-8，多认一种就要多一套猜测规则。
std::string decodeTextBytes(std::string_view bytes);

} // namespace yinxia::meta
