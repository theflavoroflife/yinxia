// design.md §14.8 util/sha1。
// 期望值全部取自 RFC 3174 的测试向量和公开的标准结果，不是从自己的实现里抄的
// ——拿实现的输出当期望值，等于什么都没测。
#include <catch2/catch_test_macros.hpp>

#include <string>

#include "util/sha1.h"

using yinxia::util::sha1Hex;

TEST_CASE("sha1 matches the RFC 3174 test vectors", "[util][sha1]") {
  CHECK(sha1Hex("abc") == "a9993e364706816aba3e25717850c26c9cd0d89d");
  CHECK(sha1Hex("abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq") ==
        "84983e441c3bd26ebaae4aa1f95129e5e54670f1");
}

TEST_CASE("sha1 of the empty string is the well known constant", "[util][sha1]") {
  CHECK(sha1Hex("") == "da39a3ee5e6b4b0d3255bfef95601890afd80709");
}

TEST_CASE("sha1 handles the padding block boundaries", "[util][sha1]") {
  // 55 字节：长度字段刚好塞得下；56 字节：必须再补一个块。这两个边界是
  // SHA-1 实现最容易写错的地方。
  CHECK(sha1Hex(std::string(55, 'a')) == "c1c8bbdc22796e28c0e15163d20899b65621d65a");
  CHECK(sha1Hex(std::string(56, 'a')) == "c2db330f6083854c99d4b5bfb6e8f29f201be699");
  CHECK(sha1Hex(std::string(64, 'a')) == "0098ba824b5c16427bd7a1122a5a442a25ec644d");
  CHECK(sha1Hex(std::string(1000000, 'a')) ==
        "34aa973cd4c4daa4f61eeb2bdbad27316534016f"); // RFC 3174 的百万 'a'
}

TEST_CASE("sha1 is sensitive to embedded nul bytes", "[util][sha1]") {
  // cover_id 算的是图片的二进制内容，中间一定有 0 字节。实现里凡是走 strlen
  // 的写法都会在这一条上露馅。
  const std::string a("\x00\x01", 2);
  const std::string b("\x00\x02", 2);
  CHECK(sha1Hex(a) != sha1Hex(b));
  CHECK(sha1Hex(a).size() == 40);
}
