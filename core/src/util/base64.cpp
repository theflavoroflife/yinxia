#include "util/base64.h"

#include <cstdint>

namespace yinxia::util {
namespace {

constexpr char kAlphabet[] = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
// 256 项的反查表：字母表里的字符是 0..63，'=' 是 -2（填充），其余 -1。
// constexpr 的好处是错一位编译期就能算出来（下面 static_assert）。
struct DecodeTable {
  signed char value[256] = {};
  constexpr DecodeTable() {
    for (auto& v : value) v = -1;
    for (signed char i = 0; i < 64; ++i) value[static_cast<unsigned char>(kAlphabet[i])] = i;
    value[static_cast<unsigned char>('=')] = -2;
  }
};
constexpr DecodeTable kDecode{};
static_assert(kDecode.value['A'] == 0 && kDecode.value['/'] == 63 && kDecode.value['-'] == -1 &&
              kDecode.value['='] == -2);

int8_t sextet(unsigned char c) {
  if (c >= 128) return -1;
  return kDecode.value[c];
}

} // namespace

std::string base64Encode(std::string_view bytes) {
  std::string out;
  out.reserve(((bytes.size() + 2) / 3) * 4);
  size_t i = 0;
  for (; i + 2 < bytes.size(); i += 3) {
    const uint32_t n = (static_cast<unsigned char>(bytes[i]) << 16) |
                       (static_cast<unsigned char>(bytes[i + 1]) << 8) |
                       static_cast<unsigned char>(bytes[i + 2]);
    out.push_back(kAlphabet[(n >> 18) & 63]);
    out.push_back(kAlphabet[(n >> 12) & 63]);
    out.push_back(kAlphabet[(n >> 6) & 63]);
    out.push_back(kAlphabet[n & 63]);
  }
  if (i < bytes.size()) {
    uint32_t n = static_cast<unsigned char>(bytes[i]) << 16;
    if (i + 1 < bytes.size()) {
      n |= static_cast<unsigned char>(bytes[i + 1]) << 8;
      out.push_back(kAlphabet[(n >> 18) & 63]);
      out.push_back(kAlphabet[(n >> 12) & 63]);
      out.push_back(kAlphabet[(n >> 6) & 63]);
      out.push_back('=');
    } else {
      out.push_back(kAlphabet[(n >> 18) & 63]);
      out.push_back(kAlphabet[(n >> 12) & 63]);
      out.push_back('=');
      out.push_back('=');
    }
  }
  return out;
}

std::optional<std::string> base64Decode(std::string_view text) {
  if (text.size() % 4 != 0) return std::nullopt;
  std::string out;
  out.reserve(text.size() / 4 * 3);
  for (size_t i = 0; i < text.size(); i += 4) {
    const int8_t a = sextet(text[i]);
    const int8_t b = sextet(text[i + 1]);
    const int8_t c = sextet(text[i + 2]);
    const int8_t d = sextet(text[i + 3]);
    if (a < 0 || b < 0) return std::nullopt; // 前两位不可能是填充
    if (c == -2 && d == -2) {
      // 一个字节：低 4 位必须是 0，否则同一个字节有两种写法。
      if ((b & 0x0F) != 0) return std::nullopt;
      out.push_back(static_cast<char>((a << 2) | (b >> 4)));
      return i + 4 == text.size() ? std::optional(std::move(out)) : std::nullopt;
    }
    if (c < 0) return std::nullopt;
    if (d == -2) {
      if ((c & 0x03) != 0) return std::nullopt;
      out.push_back(static_cast<char>((a << 2) | (b >> 4)));
      out.push_back(static_cast<char>((b << 4) | (c >> 2)));
      return i + 4 == text.size() ? std::optional(std::move(out)) : std::nullopt;
    }
    if (d < 0) return std::nullopt;
    out.push_back(static_cast<char>((a << 2) | (b >> 4)));
    out.push_back(static_cast<char>((b << 4) | (c >> 2)));
    out.push_back(static_cast<char>((c << 6) | d));
  }
  return out;
}

} // namespace yinxia::util
