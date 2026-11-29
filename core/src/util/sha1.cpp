#include "util/sha1.h"

#include <array>
#include <cstddef>

namespace yinxia::util {
namespace {

constexpr uint32_t rotl(uint32_t v, int n) { return (v << n) | (v >> (32 - n)); }

// RFC 3174 的 80 轮主循环。一次处理一个 512 位块。
void processBlock(const unsigned char* block, std::array<uint32_t, 5>& h) {
  uint32_t w[80];
  for (int i = 0; i < 16; ++i) {
    w[i] = (uint32_t{block[i * 4]} << 24) | (uint32_t{block[i * 4 + 1]} << 16) |
           (uint32_t{block[i * 4 + 2]} << 8) | uint32_t{block[i * 4 + 3]};
  }
  for (int i = 16; i < 80; ++i) {
    w[i] = rotl(w[i - 3] ^ w[i - 8] ^ w[i - 14] ^ w[i - 16], 1);
  }

  uint32_t a = h[0], b = h[1], c = h[2], d = h[3], e = h[4];
  for (int i = 0; i < 80; ++i) {
    uint32_t f = 0, k = 0;
    if (i < 20) {
      f = (b & c) | (~b & d);
      k = 0x5A827999u;
    } else if (i < 40) {
      f = b ^ c ^ d;
      k = 0x6ED9EBA1u;
    } else if (i < 60) {
      f = (b & c) | (b & d) | (c & d);
      k = 0x8F1BBCDCu;
    } else {
      f = b ^ c ^ d;
      k = 0xCA62C1D6u;
    }
    const uint32_t temp = rotl(a, 5) + f + e + k + w[i];
    e = d;
    d = c;
    c = rotl(b, 30);
    b = a;
    a = temp;
  }
  h[0] += a;
  h[1] += b;
  h[2] += c;
  h[3] += d;
  h[4] += e;
}

} // namespace

std::string sha1Hex(std::string_view data) {
  std::array<uint32_t, 5> h = {0x67452301u, 0xEFCDAB89u, 0x98BADCFEu, 0x10325476u,
                               0xC3D2E1F0u};

  const auto* bytes = reinterpret_cast<const unsigned char*>(data.data());
  const size_t total = data.size();
  size_t offset = 0;
  for (; offset + 64 <= total; offset += 64) processBlock(bytes + offset, h);

  // 收尾：剩余字节 + 0x80 + 若干 0 + 64 位的**比特**长度（大端）。
  // 尾巴不够放 8 字节长度时要多补一个块——漏掉这一支就只在特定长度上出错，
  // 是这类实现最常见的 bug，所以下面有专门的用例盯着 55/56/64 字节边界。
  unsigned char tail[128] = {0};
  const size_t rest = total - offset;
  for (size_t i = 0; i < rest; ++i) tail[i] = bytes[offset + i];
  tail[rest] = 0x80;
  const size_t tailLen = (rest < 56) ? 64 : 128;

  const uint64_t bitLength = static_cast<uint64_t>(total) * 8;
  for (int i = 0; i < 8; ++i) {
    tail[tailLen - 1 - static_cast<size_t>(i)] =
        static_cast<unsigned char>((bitLength >> (8 * i)) & 0xFF);
  }
  for (size_t i = 0; i < tailLen; i += 64) processBlock(tail + i, h);

  static constexpr char kHex[] = "0123456789abcdef";
  std::string out;
  out.reserve(40);
  for (uint32_t word : h) {
    for (int shift = 28; shift >= 0; shift -= 4) {
      out.push_back(kHex[(word >> shift) & 0xF]);
    }
  }
  return out;
}

} // namespace yinxia::util
