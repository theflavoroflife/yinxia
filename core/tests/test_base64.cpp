// 覆盖 core/src/util/base64.h（design.md §19.10.4 / §19.10.5：投递箱文件内容和
// library.json 的盐、keyCheck 都以 base64 文本过 FFI 的 JSON 边界）：
//   1) RFC 4648 §10 的向量（含 0 / 1 / 2 字节尾巴）；
//   2) 任意长度往返；
//   3) 解码对坏输入一律拒绝：长度不是 4 的倍数、字母表外的字符、填充位置不对、
//      非规范编码（尾巴里多出来的位不是 0）。
//
// 注意：TEST_CASE 名字一律 ASCII（design.md §16.7 第 4 条踩坑记录）。
#include "util/base64.h"

#include <string>

#include <catch2/catch_test_macros.hpp>

using yinxia::util::base64Decode;
using yinxia::util::base64Encode;

TEST_CASE("base64: RFC 4648 test vectors", "[util][base64]") {
  CHECK(base64Encode("") == "");
  CHECK(base64Encode("f") == "Zg==");
  CHECK(base64Encode("fo") == "Zm8=");
  CHECK(base64Encode("foo") == "Zm9v");
  CHECK(base64Encode("foob") == "Zm9vYg==");
  CHECK(base64Encode("fooba") == "Zm9vYmE=");
  CHECK(base64Encode("foobar") == "Zm9vYmFy");

  CHECK(base64Decode("") == std::optional<std::string>(""));
  CHECK(base64Decode("Zg==") == std::optional<std::string>("f"));
  CHECK(base64Decode("Zm8=") == std::optional<std::string>("fo"));
  CHECK(base64Decode("Zm9v") == std::optional<std::string>("foo"));
  CHECK(base64Decode("Zm9vYg==") == std::optional<std::string>("foob"));
  CHECK(base64Decode("Zm9vYmE=") == std::optional<std::string>("fooba"));
  CHECK(base64Decode("Zm9vYmFy") == std::optional<std::string>("foobar"));
}

TEST_CASE("base64: every length round trips, including bytes 0x00 and 0xff", "[util][base64]") {
  std::string bytes;
  for (int i = 0; i < 300; ++i) {
    bytes.push_back(static_cast<char>((i * 37 + 1) & 0xFF));
    auto back = base64Decode(base64Encode(bytes));
    REQUIRE(back.has_value());
    CHECK(*back == bytes);
  }
  const std::string raw("\x00\xff\x10\x80\x01", 5);
  CHECK(base64Encode(raw) == "AP8QgAE=");
  CHECK(base64Decode("AP8QgAE=") == std::optional<std::string>(raw));
}

TEST_CASE("base64: decoding rejects malformed input instead of guessing", "[util][base64]") {
  CHECK_FALSE(base64Decode("A").has_value());        // 长度不是 4 的倍数
  CHECK_FALSE(base64Decode("AB=C").has_value());     // 填充只在末尾
  CHECK_FALSE(base64Decode("A===").has_value());     // 前两位不能是填充
  CHECK_FALSE(base64Decode("====").has_value());
  CHECK_FALSE(base64Decode("AB CD").has_value());    // 空格
  CHECK_FALSE(base64Decode("AB-CD").has_value());    // URL 安全字母表不认
  CHECK_FALSE(base64Decode("AB_CD").has_value());
  CHECK_FALSE(base64Decode("AB=CD").has_value());
  CHECK_FALSE(base64Decode("Zh==").has_value());     // 非规范：'h' 低 4 位不为 0
  CHECK_FALSE(base64Decode("Zm9=").has_value());     // 非规范：'9' 低 2 位不为 0
  CHECK_FALSE(base64Decode(std::string("Zm9v\0", 5)).has_value());
}
