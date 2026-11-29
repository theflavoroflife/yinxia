#include "util/uuidv7.h"

#include <array>
#include <chrono>
#include <cstdint>
#include <cstdio>
#include <random>

namespace yinxia::util {
namespace {

// 每个线程一个引擎：避免加锁，也避免多线程共用一个 mt19937 造成数据竞争。
std::mt19937_64& engine() {
  static thread_local std::mt19937_64 eng{std::random_device{}()};
  return eng;
}

} // namespace

std::string uuidv7() {
  // 布局（RFC 9562 §5.7）：
  //   48 bit  unix_ts_ms
  //    4 bit  version (0b0111)
  //   12 bit  rand_a
  //    2 bit  variant (0b10)
  //   62 bit  rand_b
  const auto nowMs = std::chrono::duration_cast<std::chrono::milliseconds>(
                         std::chrono::system_clock::now().time_since_epoch())
                         .count();
  const auto ts = static_cast<uint64_t>(nowMs) & 0xFFFFFFFFFFFFULL;

  const uint64_t r1 = engine()();
  const uint64_t r2 = engine()();

  std::array<uint8_t, 16> b{};
  b[0] = static_cast<uint8_t>(ts >> 40);
  b[1] = static_cast<uint8_t>(ts >> 32);
  b[2] = static_cast<uint8_t>(ts >> 24);
  b[3] = static_cast<uint8_t>(ts >> 16);
  b[4] = static_cast<uint8_t>(ts >> 8);
  b[5] = static_cast<uint8_t>(ts);

  b[6] = static_cast<uint8_t>(0x70 | ((r1 >> 8) & 0x0F)); // version 7 + rand_a 高 4 位
  b[7] = static_cast<uint8_t>(r1 & 0xFF);                 // rand_a 低 8 位
  b[8] = static_cast<uint8_t>(0x80 | ((r2 >> 56) & 0x3F)); // variant 10 + rand_b 高 6 位
  for (int i = 9; i < 16; ++i) {
    b[i] = static_cast<uint8_t>(r2 >> (8 * (15 - i)));
  }

  static constexpr char kHex[] = "0123456789abcdef";
  std::string out;
  out.reserve(36);
  for (int i = 0; i < 16; ++i) {
    if (i == 4 || i == 6 || i == 8 || i == 10) out.push_back('-');
    out.push_back(kHex[b[i] >> 4]);
    out.push_back(kHex[b[i] & 0x0F]);
  }
  return out;
}

} // namespace yinxia::util
