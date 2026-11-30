#include "meta/encoding_fix.h"

#include <array>
#include <cstdint>
#include <optional>
#include <vector>

namespace yinxia::meta {
namespace {

// ---- GB18030 双字节区（= GBK 全集）的解码表 ----
// 生成器见 tools/gen_gb18030_table/，产物提交进仓库，运行时不依赖任何平台编码 API。
// 不自带表的话 Android 上就没得用（NDK 既没有 iconv 也没有 MultiByteToWideChar），
// 而且三端必须修出完全一样的结果，否则同一个库在不同设备上曲名都不一样。
constexpr int kTrailCount = 190;
constexpr uint16_t kGbkTable[] =
#include "meta/gb18030_table.inc"
    ;
static_assert(sizeof(kGbkTable) / sizeof(kGbkTable[0]) == 126 * kTrailCount,
              "GBK table shape changed; regenerate with tools/gen_gb18030_table");

// GB18030 还有四字节序列（BMP 里 GBK 放不下的字 + 增补平面）。这里一律不认：
// 会产生这种乱码的年代，写标签的软件只会 GBK，而多认一种编码就多一份误判风险。
int trailIndex(unsigned char trail) {
  if (trail >= 0x40 && trail <= 0x7E) return trail - 0x40;
  if (trail >= 0x80 && trail <= 0xFE) return trail - 0x41;
  return -1;
}

// ---- UTF-8 基本操作 ----

void appendUtf8(uint32_t cp, std::string& out) {
  if (cp < 0x80) {
    out.push_back(static_cast<char>(cp));
  } else if (cp < 0x800) {
    out.push_back(static_cast<char>(0xC0 | (cp >> 6)));
    out.push_back(static_cast<char>(0x80 | (cp & 0x3F)));
  } else if (cp < 0x10000) {
    out.push_back(static_cast<char>(0xE0 | (cp >> 12)));
    out.push_back(static_cast<char>(0x80 | ((cp >> 6) & 0x3F)));
    out.push_back(static_cast<char>(0x80 | (cp & 0x3F)));
  } else {
    out.push_back(static_cast<char>(0xF0 | (cp >> 18)));
    out.push_back(static_cast<char>(0x80 | ((cp >> 12) & 0x3F)));
    out.push_back(static_cast<char>(0x80 | ((cp >> 6) & 0x3F)));
    out.push_back(static_cast<char>(0x80 | (cp & 0x3F)));
  }
}

struct Utf8Scan {
  bool valid = false;
  int multiByteCount = 0; // 多字节序列的个数，用来区分"纯 ASCII"和"真有非 ASCII"
  std::vector<uint32_t> codePoints;
};

// 严格解码：拒绝过长编码、代理区、超出 U+10FFFF。宽松一点就会把随机字节
// 认成合法 UTF-8，直接推高误判率。
Utf8Scan scanUtf8(std::string_view s) {
  Utf8Scan scan;
  scan.codePoints.reserve(s.size());
  size_t i = 0;
  while (i < s.size()) {
    auto b0 = static_cast<unsigned char>(s[i]);
    uint32_t cp = 0;
    int extra = 0;
    uint32_t lowest = 0;
    if (b0 < 0x80) {
      cp = b0;
    } else if ((b0 & 0xE0) == 0xC0) {
      cp = b0 & 0x1Fu; extra = 1; lowest = 0x80;
    } else if ((b0 & 0xF0) == 0xE0) {
      cp = b0 & 0x0Fu; extra = 2; lowest = 0x800;
    } else if ((b0 & 0xF8) == 0xF0) {
      cp = b0 & 0x07u; extra = 3; lowest = 0x10000;
    } else {
      return scan; // 0x80-0xBF 当首字节，或 0xF8+
    }
    if (i + static_cast<size_t>(extra) >= s.size() && extra > 0) return scan;
    for (int k = 1; k <= extra; ++k) {
      auto bk = static_cast<unsigned char>(s[i + static_cast<size_t>(k)]);
      if ((bk & 0xC0) != 0x80) return scan;
      cp = (cp << 6) | (bk & 0x3Fu);
    }
    if (extra > 0) {
      if (cp < lowest) return scan;                        // 过长编码
      if (cp >= 0xD800 && cp <= 0xDFFF) return scan;       // 代理区
      if (cp > 0x10FFFF) return scan;
      ++scan.multiByteCount;
    }
    scan.codePoints.push_back(cp);
    i += static_cast<size_t>(extra) + 1;
  }
  scan.valid = true;
  return scan;
}

// 把"被当成 Latin-1 解码过"的字符串倒回原始字节。任何一个码点超过 0xFF 就说明
// 它不是这么来的（真正的中文、日文、emoji 都会在这里被挡掉），直接放弃。
std::optional<std::string> recoverLatin1Bytes(const Utf8Scan& scan) {
  std::string bytes;
  bytes.reserve(scan.codePoints.size());
  for (uint32_t cp : scan.codePoints) {
    if (cp > 0xFF) return std::nullopt;
    bytes.push_back(static_cast<char>(cp));
  }
  return bytes;
}

struct GbkDecode {
  bool ok = false;
  std::string utf8;
  int pairs = 0;      // 解出来的双字节序列数
  int corePairs = 0;  // 其中两个字节都 ≥ 0xA1 的（GB2312 基本区）
  // 前后都紧贴 ASCII 字母的"孤字"（恰好一个双字节对）。西欧文字里两个相邻的
  // 重音字母长在单词中间（Can|çõ|es、Gr|öß|e），凑成的正是这种形状；而中文
  // 乱码里一个汉字左右都夹着英文字母（"A乐B"）几乎见不到。
  int sandwiched = 0;
};

bool isPrivateUse(uint32_t cp) { return cp >= 0xE000 && cp <= 0xF8FF; }

bool isAsciiLetter(unsigned char c) { return (c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z'); }

GbkDecode decodeGbk(std::string_view bytes) {
  GbkDecode out;
  std::string utf8;
  utf8.reserve(bytes.size());
  size_t i = 0;
  bool lastWasLetter = false;   // 上一个字节是 ASCII 字母
  int runPairs = 0;             // 当前这段连续双字节对的个数
  bool runAfterLetter = false;  // 这段是不是紧跟在字母后面开始的
  while (i < bytes.size()) {
    auto b0 = static_cast<unsigned char>(bytes[i]);
    if (b0 < 0x80) {
      if (runPairs == 1 && runAfterLetter && isAsciiLetter(b0)) ++out.sandwiched;
      runPairs = 0;
      lastWasLetter = isAsciiLetter(b0);
      utf8.push_back(static_cast<char>(b0));
      ++i;
      continue;
    }
    if (b0 < 0x81 || i + 1 >= bytes.size()) return out; // 0x80 不是合法首字节；尾部截断
    auto b1 = static_cast<unsigned char>(bytes[i + 1]);
    int ti = trailIndex(b1);
    if (ti < 0) return out;
    uint16_t cp = kGbkTable[static_cast<size_t>(b0 - 0x81) * kTrailCount + ti];
    if (cp == 0) return out;
    // GBK 的造字区（PUA）在真实标签里不可能出现，出现了说明判断本身就错了。
    if (isPrivateUse(cp)) return out;
    appendUtf8(cp, utf8);
    ++out.pairs;
    if (b0 >= 0xA1 && b1 >= 0xA1) ++out.corePairs;
    if (runPairs == 0) runAfterLetter = lastWasLetter;
    ++runPairs;
    lastWasLetter = false;
    i += 2;
  }
  out.ok = true;
  out.utf8 = std::move(utf8);
  return out;
}

// ---- 判定 ----
// 返回修好的字符串；判定不成立返回 nullopt。
std::optional<std::string> tryFix(std::string_view utf8) {
  auto scan = scanUtf8(utf8);
  if (!scan.valid) return std::nullopt;       // 不是合法 UTF-8，无从下手
  if (scan.multiByteCount == 0) return std::nullopt; // 纯 ASCII，没有可修的

  auto bytes = recoverLatin1Bytes(scan);
  if (!bytes) return std::nullopt;            // 含真正的非 Latin-1 字符，是正常文本

  // 情况一：Latin-1 帧里塞的其实是 UTF-8（"Ã¤" 那一类）。
  // UTF-8 的自校验性很强，随机的西欧文字凑成一串合法多字节序列的概率极低，
  // 所以这一条可以放在前面、条件也可以松一点。
  auto asUtf8 = scanUtf8(*bytes);
  if (asUtf8.valid && asUtf8.multiByteCount > 0) return *bytes;

  // 情况二：Latin-1 帧里塞的是 GBK。这一条必须严，因为"合法的 GBK 双字节序列"
  // 这个条件太容易被正常的西欧文字满足了。四道 guard：
  auto gbk = decodeGbk(*bytes);
  if (!gbk.ok) return std::nullopt;        // (1) 每个高位字节都得被一个合法双字节序列吃掉
  if (gbk.pairs < 2) return std::nullopt;  // (2) 至少两个汉字。
                                           //     "ação" 的 ç+ã 正好是一个合法 GBK 对，
                                           //     只认一个就会把它改成汉字；中文标签几乎
                                           //     不可能只有一个字，这条换来的漏修可以接受
  if (gbk.corePairs == 0) return std::nullopt; // (3) 至少一个 GB2312 基本区的字。
                                               //     "Björk" 的 (0xF6,'r') 虽然是合法的
                                               //     GBK 扩展区序列，但基本区一个都没有
  if (gbk.sandwiched > 0) return std::nullopt; // (4) 没有夹在两个字母中间的孤字。
                                               //     "Canções e Situações" 的两处 çõ
                                               //     能过前三道，却是两个单词的中段
  return gbk.utf8;
}

// ---- 整段文本解码（decodeTextBytes 用）----

constexpr uint32_t kReplacement = 0xFFFD;

std::string decodeUtf16(std::string_view bytes, bool littleEndian) {
  std::string out;
  out.reserve(bytes.size());
  auto unitAt = [&](size_t i) -> uint32_t {
    auto lo = static_cast<unsigned char>(bytes[i]);
    auto hi = static_cast<unsigned char>(bytes[i + 1]);
    return littleEndian ? (static_cast<uint32_t>(hi) << 8 | lo)
                        : (static_cast<uint32_t>(lo) << 8 | hi);
  };
  size_t i = 0;
  while (i + 1 < bytes.size()) { // 奇数长度的最后一个字节是截断，丢掉
    uint32_t u = unitAt(i);
    i += 2;
    if (u >= 0xD800 && u <= 0xDBFF) {
      if (i + 1 < bytes.size()) {
        uint32_t low = unitAt(i);
        if (low >= 0xDC00 && low <= 0xDFFF) {
          i += 2;
          appendUtf8(0x10000 + ((u - 0xD800) << 10) + (low - 0xDC00), out);
          continue;
        }
      }
      appendUtf8(kReplacement, out); // 落单的高代理
      continue;
    }
    if (u >= 0xDC00 && u <= 0xDFFF) u = kReplacement; // 落单的低代理
    appendUtf8(u, out);
  }
  return out;
}

// 宽松版 GBK：和 decodeGbk 共用一张表，但遇到解不动的字节不放弃，换成 U+FFFD
// 往下走。decodeGbk 是"判定"（错一个字节就说明猜错了），这里是"尽力而为"。
std::string decodeGbkLenient(std::string_view bytes) {
  std::string out;
  out.reserve(bytes.size() + bytes.size() / 2);
  size_t i = 0;
  while (i < bytes.size()) {
    auto b0 = static_cast<unsigned char>(bytes[i]);
    if (b0 < 0x80) {
      out.push_back(static_cast<char>(b0));
      ++i;
      continue;
    }
    if (b0 >= 0x81 && b0 <= 0xFE && i + 1 < bytes.size()) {
      auto b1 = static_cast<unsigned char>(bytes[i + 1]);
      // GB18030 的四字节序列（第二字节是数字）：表里没有，整段吞掉换一个替换符，
      // 不然后面三个字节会被拆成一个数字加一对乱码。
      if (b1 >= 0x30 && b1 <= 0x39 && i + 3 < bytes.size()) {
        appendUtf8(kReplacement, out);
        i += 4;
        continue;
      }
      int ti = trailIndex(b1);
      if (ti >= 0) {
        uint16_t cp = kGbkTable[static_cast<size_t>(b0 - 0x81) * kTrailCount + ti];
        appendUtf8(cp == 0 ? kReplacement : cp, out);
        i += 2;
        continue;
      }
    }
    appendUtf8(kReplacement, out);
    ++i;
  }
  return out;
}

} // namespace

bool looksLikeMojibake(std::string_view utf8) { return tryFix(utf8).has_value(); }

std::string decodeTextBytes(std::string_view bytes) {
  if (bytes.size() >= 2) {
    auto b0 = static_cast<unsigned char>(bytes[0]);
    auto b1 = static_cast<unsigned char>(bytes[1]);
    if (b0 == 0xFF && b1 == 0xFE) return decodeUtf16(bytes.substr(2), /*littleEndian=*/true);
    if (b0 == 0xFE && b1 == 0xFF) return decodeUtf16(bytes.substr(2), /*littleEndian=*/false);
  }
  if (bytes.size() >= 3 && bytes.substr(0, 3) == "\xEF\xBB\xBF") bytes.remove_prefix(3);
  if (scanUtf8(bytes).valid) return std::string(bytes);
  return decodeGbkLenient(bytes);
}

std::string fixMojibake(std::string_view utf8) {
  if (auto fixed = tryFix(utf8)) return *fixed;
  return std::string(utf8);
}

void fixTags(RawTags& tags) {
  auto fixField = [](std::optional<std::string>& field) {
    if (field) *field = fixMojibake(*field);
  };
  fixField(tags.title);
  fixField(tags.artist);
  fixField(tags.album);
  fixField(tags.albumArtist);
  fixField(tags.genre);
}

} // namespace yinxia::meta
