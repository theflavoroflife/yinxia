// design.md §5.3：base62 分数索引实现。算法与业界常见的
// "fractional indexing"（如 Figma 博客描述的方案）同源，这里给出不含整数部分的
// 简化版本：足以支撑歌单排序这种"偶尔乱序插入/拖动"的场景，不追求支持
// 极端的"永远只在同一端插入几十万次"这类工作负载下的理论最优增长率。
#include "db/fractional_index.h"

#include <optional>
#include <stdexcept>

namespace yinxia::db {
namespace {

// ASCII 升序排列："0"-"9" < "A"-"Z" < "a"-"z"，恰好和 SQLite 默认的
// BINARY collation（逐字节比较）给出的顺序一致，所以 sort_key 可以直接当
// TEXT 列用默认排序，不需要自定义 collation。
constexpr std::string_view kDigits =
    "0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz";
constexpr int kBase = 62;

int digitValue(char c) {
  auto pos = kDigits.find(c);
  if (pos == std::string_view::npos) {
    throw std::invalid_argument(std::string("fractional_index: 不合法的字符 '") + c + "'");
  }
  return static_cast<int>(pos);
}

std::string defaultStart() {
  // 空列表时的起始 key：取字母表正中间，两边都留足够的扩展空间。
  return std::string(1, kDigits[kBase / 2]);
}

// a、b 均为"真实存在"的 key（规范形式：不以 kDigits[0]='0' 结尾）；
// b 为 std::nullopt 表示"无上界"（只需要比 a 大，不需要比谁小）。
// 要求：若 b 有值，a < b。返回严格介于两者之间的最短 key。
std::string midpoint(std::string_view a, std::optional<std::string_view> b) {
  if (b) {
    // 去掉公共前缀：a 用 '0'（最小数字）补到和 b 一样长再比较，
    // 公共前缀部分直接保留，只在第一个分叉的数位上递归处理。
    size_t n = 0;
    for (;;) {
      char ca = n < a.size() ? a[n] : kDigits[0];
      if (n < b->size() && ca == (*b)[n]) {
        ++n;
        continue;
      }
      break;
    }
    if (n > 0) {
      std::string_view aRest = n < a.size() ? a.substr(n) : std::string_view();
      return std::string(b->substr(0, n)) + midpoint(aRest, b->substr(n));
    }
  }

  int digitA = a.empty() ? 0 : digitValue(a[0]);
  int digitB = b ? digitValue((*b)[0]) : kBase;

  if (digitB - digitA > 1) {
    int mid = digitA + (digitB - digitA) / 2;
    return std::string(1, kDigits[mid]);
  }

  // 两个数位相邻（差 1）：
  if (b && b->size() > 1) {
    // b 比它自己的首位数字还长，任何字符串的真前缀天然比它本身小，
    // 直接取 b 的首位数字即可（既 > a，又 < b），不需要再递归。
    return std::string(1, (*b)[0]);
  }
  // b 为空，或者 b 只有一位数字：固定当前数位等于 a 的数位（而不是 a 和 b 之间的某个值，
  // 因为两者已经相邻、中间没有空隙），往后递归找一个比 a 剩余部分更大、且不受 b 约束的值
  // （第一位已经严格小于 b 的对应数位，整串必然小于 b，不需要继续比较）。
  std::string_view aTail = a.empty() ? std::string_view() : a.substr(1);
  return std::string(1, kDigits[digitA]) + midpoint(aTail, std::nullopt);
}

// 返回严格小于 key 的最短 key。key 必须是真实存在、规范形式的非空 key。
std::string decrementBefore(std::string_view key) {
  int d0 = digitValue(key[0]);
  if (d0 > 1) {
    return std::string(1, kDigits[d0 - 1]);
  }
  if (d0 == 1) {
    // 直接减一会落到 kDigits[0]='0'——这个值被保留为"绝对下界"哨兵，
    // 不允许作为真实存储的 key（否则将来没有办法再生成比它更小的值）。
    // 改为首位对齐到 '0'（已经严格小于 key 的首位，整串必然更小），
    // 再接一个任意合法字符把长度撑开，保持"不以 '0' 结尾"的规范形式。
    return std::string(1, kDigits[0]) + std::string(1, kDigits[kBase / 2]);
  }
  // d0 == 0：key 的首位已经是最小数字，前缀对齐，继续往 key 的剩余部分里找空隙。
  if (key.size() == 1) {
    // 正常不会走到这里：本模块从不会生成裸 "0" 作为真实 key（上面 d0==1 的
    // 分支已经避开了这个结果）。真撞上说明有代码手工塞了一个 "0" 进来，
    // 这是调用方的用法错误，报错比悄悄生成错误的顺序更安全。
    throw std::invalid_argument("fractional_index: \"0\" 是保留的哨兵值，不能作为真实 key");
  }
  return std::string(1, kDigits[0]) + decrementBefore(key.substr(1));
}

} // namespace

std::string keyAfter(std::string_view last) {
  if (last.empty()) return defaultStart();
  return midpoint(last, std::nullopt);
}

std::string keyBefore(std::string_view first) {
  if (first.empty()) return defaultStart();
  return decrementBefore(first);
}

std::string keyBetween(std::string_view a, std::string_view b) {
  if (a.empty() && b.empty()) return defaultStart();
  if (a.empty()) return keyBefore(b);
  if (b.empty()) return keyAfter(a);
  if (a >= b) {
    throw std::invalid_argument("fractional_index::keyBetween: 要求 a < b");
  }
  return midpoint(a, b);
}

} // namespace yinxia::db
