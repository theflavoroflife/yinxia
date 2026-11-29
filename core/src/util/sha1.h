#pragma once
#include <cstdint>
#include <string>
#include <string_view>

namespace yinxia::util {

// SHA-1，只用来做**内容寻址**：封面缓存的 cover_id（design.md §6.2）、将来可能
// 还有 tracks.content_id。
//
// 为什么还用 SHA-1：它早就不该用于签名或防篡改，但这里的需求只是"同一张图算出
// 同一个名字、不同的图极大概率不撞"，抗碰撞强度不进入威胁模型——构造碰撞的人
// 能做到的事情，不过是让自己的两张封面共用一个缓存文件。换成 SHA-256 只是把
// 40 个十六进制字符变成 64 个，没有任何实际收益，反而让已经写进库的 cover_id
// 全部作废。真要换，走一次迁移、把 cover_id 带上算法前缀即可。
//
// 自己实现而不是调 OpenSSL/CryptoAPI：核心要原样编进 Android/iOS，多拖一个
// 平台相关依赖不值当，而 SHA-1 本身只有几十行。
std::string sha1Hex(std::string_view data);

} // namespace yinxia::util
