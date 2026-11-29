#pragma once
#include <cstddef>
#include <cstdint>
#include <string>
#include <string_view>

namespace yinxia::util {

// SHA-256。和 sha1.h 的用途**不一样**：那个是内容寻址（给封面取个名字），
// 这个是**校验**——在线曲源给出文件摘要时，下载完要确认拿到的字节确实是那个
// 文件（design.md §6.5）。校验要防的是"中间人换了内容"和"传输静默损坏"，
// 抗碰撞强度进入威胁模型，所以这里不能用 SHA-1。
//
// 同样自己实现而不是拖 OpenSSL：核心要原样编进 Android/iOS（§18）。
//
// 流式接口，因为下载是一边写盘一边算的——把整个文件读进内存再算，对一张
// 无损专辑来说是几百 MB 的无谓分配。
class Sha256 {
 public:
  Sha256();

  void update(const void* data, size_t len);
  void update(std::string_view data) { update(data.data(), data.size()); }

  /// 取 64 个小写十六进制字符。调用之后这个对象不能再 update——
  /// 要再算一次就新建一个。
  std::string finishHex();

 private:
  void compress(const unsigned char block[64]);

  uint32_t state_[8];
  uint64_t bits_ = 0;
  unsigned char buffer_[64];
  size_t pending_ = 0;
};

/// 一次性版本，给短数据和单测用。
std::string sha256Hex(std::string_view data);

} // namespace yinxia::util
