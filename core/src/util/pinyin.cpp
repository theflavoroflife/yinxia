#include "util/pinyin.h"
#include "util/pinyin_table.h"

#include <algorithm>
#include <array>
#include <cstdint>
#include <string>

namespace yinxia::util {
namespace {

inline char asciiLower(char c) {
  return (c >= 'A' && c <= 'Z') ? static_cast<char>(c + 32) : c;
}

inline bool isAsciiAlnum(uint32_t cp) {
  return (cp >= '0' && cp <= '9') || (cp >= 'a' && cp <= 'z') || (cp >= 'A' && cp <= 'Z');
}

inline bool isAsciiSpace(char c) {
  return c == ' ' || c == '\t' || c == '\r' || c == '\n';
}

// 简单稳健的 UTF-8 解码：非法字节跳过 1 字节返回 0xFFFD。
uint32_t decodeUtf8(std::string_view s, size_t& i) {
  const unsigned char b0 = static_cast<unsigned char>(s[i]);
  if (b0 < 0x80) {
    ++i;
    return b0;
  }
  if ((b0 & 0xE0) == 0xC0 && i + 1 < s.size()) {
    const unsigned char b1 = static_cast<unsigned char>(s[i + 1]);
    if ((b1 & 0xC0) == 0x80) {
      i += 2;
      return ((b0 & 0x1Fu) << 6) | (b1 & 0x3Fu);
    }
  } else if ((b0 & 0xF0) == 0xE0 && i + 2 < s.size()) {
    const unsigned char b1 = static_cast<unsigned char>(s[i + 1]);
    const unsigned char b2 = static_cast<unsigned char>(s[i + 2]);
    if ((b1 & 0xC0) == 0x80 && (b2 & 0xC0) == 0x80) {
      i += 3;
      return ((b0 & 0x0Fu) << 12) | ((b1 & 0x3Fu) << 6) | (b2 & 0x3Fu);
    }
  } else if ((b0 & 0xF8) == 0xF0 && i + 3 < s.size()) {
    const unsigned char b1 = static_cast<unsigned char>(s[i + 1]);
    const unsigned char b2 = static_cast<unsigned char>(s[i + 2]);
    const unsigned char b3 = static_cast<unsigned char>(s[i + 3]);
    if ((b1 & 0xC0) == 0x80 && (b2 & 0xC0) == 0x80 && (b3 & 0xC0) == 0x80) {
      i += 4;
      return ((b0 & 0x07u) << 18) | ((b1 & 0x3Fu) << 12) | ((b2 & 0x3Fu) << 6) | (b3 & 0x3Fu);
    }
  }
  ++i;
  return 0xFFFDu;
}

bool containsAsciiCaseInsensitive(std::string_view haystack, std::string_view needle) {
  if (needle.empty()) return true;
  if (needle.size() > haystack.size()) return false;
  const size_t limit = haystack.size() - needle.size();
  for (size_t i = 0; i <= limit; ++i) {
    size_t j = 0;
    while (j < needle.size() && asciiLower(haystack[i + j]) == asciiLower(needle[j])) {
      ++j;
    }
    if (j == needle.size()) return true;
  }
  return false;
}

struct MatchUnit {
  enum class Kind : uint8_t { kAscii, kHanzi, kOther };
  Kind kind = Kind::kOther;
  char ascii = 0;
  uint8_t sylCount = 0;
  std::array<std::string_view, 8> syls{};
};

void fillHanziSyllables(uint32_t cp, MatchUnit& unit) {
  const uint32_t off = cp - detail::kHanziStart;
  const uint16_t primary = detail::kHanziPrimary[off];
  if (primary != 0) {
    unit.syls[unit.sylCount++] = detail::kPinyinSyllables[primary];
  }
  // 在有序的 kHanziPolyphones 中二分查找额外多音字读音。
  constexpr size_t kPolyLen =
      sizeof(detail::kHanziPolyphones) / sizeof(detail::kHanziPolyphones[0]);
  const uint32_t keyLo = off << 10;
  const uint32_t* begin = detail::kHanziPolyphones;
  const uint32_t* end = begin + kPolyLen;
  const uint32_t* it = std::lower_bound(begin, end, keyLo);
  while (it != end && (*it >> 10) == off && unit.sylCount < unit.syls.size()) {
    const uint32_t sylIdx = *it & 0x3FFu;
    if (sylIdx > 0) {
      unit.syls[unit.sylCount++] = detail::kPinyinSyllables[sylIdx];
    }
    ++it;
  }
}

bool matchUnitsFrom(const std::vector<MatchUnit>& units,
                    size_t uIdx,
                    std::string_view token,
                    size_t tPos,
                    int& budget) {
  if (tPos >= token.size()) return true;
  if (uIdx >= units.size()) return false;
  if (budget-- <= 0) return false;

  const MatchUnit& u = units[uIdx];
  if (u.kind == MatchUnit::Kind::kAscii) {
    if (token[tPos] == u.ascii) {
      return matchUnitsFrom(units, uIdx + 1, token, tPos + 1, budget);
    }
    return false;
  }
  if (u.kind != MatchUnit::Kind::kHanzi || u.sylCount == 0) {
    return false;
  }

  const size_t rem = token.size() - tPos;
  for (uint8_t k = 0; k < u.sylCount; ++k) {
    const std::string_view syl = u.syls[k];
    if (syl.empty()) continue;
    // 1. 剩余查询词是当前音节的前缀（含完整匹配最后一个字的全拼或首字母）→ 命中。
    if (rem <= syl.size() && token.compare(tPos, rem, syl, 0, rem) == 0) {
      return true;
    }
    // 2. 完整音节匹配，继续向下一个字推进。
    if (rem > syl.size() && token.compare(tPos, syl.size(), syl) == 0) {
      if (matchUnitsFrom(units, uIdx + 1, token, tPos + syl.size(), budget)) {
        return true;
      }
    }
    // 3. 首字母简拼匹配（当音节长度 > 1 时尝试只消费首字母进入下一字）。
    if (syl.size() > 1 && token[tPos] == syl[0]) {
      if (matchUnitsFrom(units, uIdx + 1, token, tPos + 1, budget)) {
        return true;
      }
    }
  }
  return false;
}

} // namespace

bool matchesPinyinToken(std::string_view text, std::string_view token) {
  if (token.empty()) return true;
  if (text.empty()) return false;

  // 1. 快速路径：原文大小写不敏感子串命中（覆盖中文、英文、数字、日韩文等）。
  if (containsAsciiCaseInsensitive(text, token)) {
    return true;
  }

  // 2. 仅当查询词为纯 ASCII 字母/数字时启用拼音匹配，并统一小写。
  std::string lowerToken;
  lowerToken.reserve(token.size());
  for (char c : token) {
    const unsigned char uc = static_cast<unsigned char>(c);
    if (!isAsciiAlnum(uc)) return false;
    lowerToken.push_back(asciiLower(c));
  }

  // 3. 将文本解析为匹配单元序列（汉字 + ASCII 字母数字；跳过空白与标点）。
  std::vector<MatchUnit> units;
  bool hasHanzi = false;
  size_t i = 0;
  while (i < text.size()) {
    uint32_t cp = decodeUtf8(text, i);
    // 全角 ASCII 字母数字转半角
    if (cp >= 0xFF01 && cp <= 0xFF5E) cp -= 0xFEE0;
    if (cp >= detail::kHanziStart && cp <= detail::kHanziEnd) {
      MatchUnit u;
      u.kind = MatchUnit::Kind::kHanzi;
      fillHanziSyllables(cp, u);
      if (u.sylCount > 0) {
        hasHanzi = true;
        units.push_back(u);
      }
    } else if (isAsciiAlnum(cp)) {
      MatchUnit u;
      u.kind = MatchUnit::Kind::kAscii;
      u.ascii = asciiLower(static_cast<char>(cp));
      units.push_back(u);
    } else if (cp > 0x7F && !(cp >= 0x3000 && cp <= 0x303F) &&
               !(cp >= 0xFF00 && cp <= 0xFFEF) && !(cp >= 0x2000 && cp <= 0x206F)) {
      // 其他语言文字（如日文假名、韩文、西里尔字母）作为阻断单元，避免跨词误连。
      MatchUnit u;
      u.kind = MatchUnit::Kind::kOther;
      units.push_back(u);
    }
  }
  if (!hasHanzi || units.empty()) return false;

  for (size_t start = 0; start < units.size(); ++start) {
    int budget = 256;
    if (matchUnitsFrom(units, start, lowerToken, 0, budget)) {
      return true;
    }
  }
  return false;
}

bool matchesSearchFields(const std::vector<std::string_view>& fields, std::string_view query) {
  size_t i = 0;
  bool anyToken = false;
  while (i < query.size()) {
    while (i < query.size() && isAsciiSpace(query[i])) ++i;
    if (i >= query.size()) break;
    const size_t start = i;
    while (i < query.size() && !isAsciiSpace(query[i])) ++i;
    const std::string_view token = query.substr(start, i - start);
    anyToken = true;
    bool hit = false;
    for (std::string_view field : fields) {
      if (matchesPinyinToken(field, token)) {
        hit = true;
        break;
      }
    }
    if (!hit) return false;
  }
  return !anyToken || true;
}

} // namespace yinxia::util
