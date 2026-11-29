// 覆盖 design.md §5.3 的验收标准：
//   1) keyAfter/keyBefore/keyBetween 基本语义正确；
//   2) 非法参数（a >= b、非法字符）按文档约定抛 std::invalid_argument；
//   3) 性质测试——随机的"追加到末尾/插入到开头/插入到中间"操作序列，
//      任意次数后，用字典序排序得到的顺序必须等于逻辑顺序；且单个 key
//      长度保持在一个很小的范围内（文档要求 < 64，这里顺带验证远小于它）。
//
// 注意：TEST_CASE 的名字一律用 ASCII——Windows/MinGW 下 catch_discover_tests
// 枚举用例时经过一次控制台编码往返（非 UTF-8 codepage），中文用例名会被
// 转成乱码，导致生成的 ctest 过滤条件和二进制里的真实名字对不上，
// 表现为"测试通过但 ctest 报 No tests ran"。中文注释不受影响，只是名字要避开。
#include "db/fractional_index.h"

#include <algorithm>
#include <random>
#include <stdexcept>
#include <string>
#include <vector>

#include <catch2/catch_test_macros.hpp>

using yinxia::db::keyAfter;
using yinxia::db::keyBefore;
using yinxia::db::keyBetween;

TEST_CASE("fractional_index: empty list gives a shared starting point", "[fractional_index]") {
  // 空列表时 keyAfter/keyBefore/keyBetween 三者应给出同一个起点。
  CHECK(keyAfter("") == keyBefore(""));
  CHECK(keyBetween("", "") == keyAfter(""));
}

TEST_CASE("fractional_index: keyAfter is strictly increasing", "[fractional_index]") {
  std::string k0 = keyAfter("");
  std::string k1 = keyAfter(k0);
  std::string k2 = keyAfter(k1);
  CHECK(k0 < k1);
  CHECK(k1 < k2);
}

TEST_CASE("fractional_index: keyBefore is strictly decreasing", "[fractional_index]") {
  std::string k0 = keyBefore("");
  std::string k1 = keyBefore(k0);
  std::string k2 = keyBefore(k1);
  CHECK(k2 < k1);
  CHECK(k1 < k0);
}

TEST_CASE("fractional_index: keyBetween basic interval", "[fractional_index]") {
  std::string a = keyAfter("");
  std::string b = keyAfter(a);
  std::string mid = keyBetween(a, b);
  CHECK(a < mid);
  CHECK(mid < b);
}

TEST_CASE("fractional_index: keyBetween requires a < b", "[fractional_index]") {
  std::string a = keyAfter("");
  std::string b = keyAfter(a);
  CHECK_THROWS_AS(keyBetween(b, a), std::invalid_argument);
  CHECK_THROWS_AS(keyBetween(a, a), std::invalid_argument);
}

TEST_CASE("fractional_index: invalid character throws", "[fractional_index]") {
  CHECK_THROWS_AS(keyAfter("!"), std::invalid_argument);
  CHECK_THROWS_AS(keyBetween("0", "!"), std::invalid_argument);
}

TEST_CASE("fractional_index: repeated insertion between two adjacent keys", "[fractional_index]") {
  // 最容易暴露"公共前缀处理""相邻数位退化"等边界 bug 的场景：
  // 固定在同一对相邻 key 之间反复二分插入，key 长度应该逐步增长但始终收敛。
  std::string a = keyAfter("");
  std::string b = keyAfter(a);
  for (int i = 0; i < 40; ++i) {
    std::string m = keyBetween(a, b);
    REQUIRE(a < m);
    REQUIRE(m < b);
    REQUIRE(m.size() < 64);
    b = m; // 持续往左半区间收缩，是增长最快的最坏情况
  }
}

TEST_CASE("fractional_index: property test - random insert sequence preserves order invariant", "[fractional_index]") {
  std::mt19937 rng(20261128); // 固定种子，保证测试可复现
  std::vector<std::string> keys; // 按逻辑顺序维护的 key 列表

  auto insertAt = [&](size_t pos) {
    std::string prev = pos == 0 ? "" : keys[pos - 1];
    std::string next = pos == keys.size() ? "" : keys[pos];
    std::string k = keyBetween(prev, next);
    keys.insert(keys.begin() + static_cast<long>(pos), k);
  };

  // 初始塞 1 个元素，避免空列表分支反复命中掩盖其它分支的问题。
  insertAt(0);

  constexpr int kOps = 1000;
  for (int i = 0; i < kOps; ++i) {
    std::uniform_int_distribution<size_t> posDist(0, keys.size());
    size_t pos = posDist(rng);
    insertAt(pos);
  }

  // 不变式 1：当前维护的逻辑顺序本身必须严格递增（插入时用的就是相邻区间，
  // 这里是回归检查 insertAt 自身逻辑，不是在重复测 keyBetween）。
  for (size_t i = 1; i < keys.size(); ++i) {
    REQUIRE(keys[i - 1] < keys[i]);
  }

  // 不变式 2：字典序排序后应得到同一个顺序——即 sort_key 可以直接扔给
  // SQLite 的 ORDER BY sort_key（默认 BINARY collation）用,不需要额外处理。
  std::vector<std::string> sorted = keys;
  std::sort(sorted.begin(), sorted.end());
  REQUIRE(sorted == keys);

  // 不变式 3：1000 次随机插入后单个 key 长度仍远小于文档要求的上限 64。
  size_t maxLen = 0;
  for (const auto& k : keys) maxLen = std::max(maxLen, k.size());
  REQUIRE(maxLen < 64);
}
