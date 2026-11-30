// design.md §6.2 / §14.4 `encoding_fix`。
//
// 测试里的输入怎么构造：真实世界的乱码是"GBK 字节被 TagLib 当 Latin-1 解码后转成
// UTF-8"，所以这里先写出原始 GBK 字节，再用 latin1ToUtf8() 模拟 TagLib 那一步，
// 得到的就是 readTags 实际会交上来的字符串。
#include <catch2/catch_test_macros.hpp>

#include <string>

#include "meta/encoding_fix.h"

using yinxia::meta::fixMojibake;
using yinxia::meta::fixTags;
using yinxia::meta::looksLikeMojibake;
using yinxia::meta::RawTags;

namespace {

// 每个字节 -> 同值码点 -> UTF-8。这正是 TagLib 对 ISO-8859-1 文本帧做的事。
std::string latin1ToUtf8(const std::string& bytes) {
  std::string out;
  for (unsigned char b : bytes) {
    if (b < 0x80) {
      out.push_back(static_cast<char>(b));
    } else {
      out.push_back(static_cast<char>(0xC0 | (b >> 6)));
      out.push_back(static_cast<char>(0x80 | (b & 0x3F)));
    }
  }
  return out;
}

// GBK 字节串字面量，写成 \x 形式免得源文件编码影响结果。
const std::string kZhouJieLunGbk = "\xd6\xdc\xbd\xdc\xc2\xd7";             // 周杰伦
const std::string kZhouJieLunUtf8 = "\xe5\x91\xa8\xe6\x9d\xb0\xe4\xbc\xa6";
const std::string kYueLiangGbk = "\xd4\xc2\xc1\xc1";                       // 月亮
const std::string kYueLiangUtf8 = "\xe6\x9c\x88\xe4\xba\xae";

} // namespace

TEST_CASE("fix mojibake recovers GBK tags decoded as latin1", "[meta][encoding]") {
  auto broken = latin1ToUtf8(kZhouJieLunGbk);
  REQUIRE(broken != kZhouJieLunUtf8);
  CHECK(looksLikeMojibake(broken));
  CHECK(fixMojibake(broken) == kZhouJieLunUtf8);
}

TEST_CASE("fix mojibake keeps ascii around recovered GBK", "[meta][encoding]") {
  // "周杰伦 - Jay" 这种中英混排是最常见的形态。
  auto broken = latin1ToUtf8(kZhouJieLunGbk + " - Jay");
  CHECK(fixMojibake(broken) == kZhouJieLunUtf8 + " - Jay");
}

TEST_CASE("fix mojibake recovers utf8 stuffed into a latin1 frame", "[meta][encoding]") {
  // 另一种变体：帧标成 Latin-1，里面其实是 UTF-8 字节。
  auto broken = latin1ToUtf8(kYueLiangUtf8);
  CHECK(looksLikeMojibake(broken));
  CHECK(fixMojibake(broken) == kYueLiangUtf8);
}

TEST_CASE("fix mojibake leaves correct utf8 alone", "[meta][encoding]") {
  // 已经正确的中文：码点都 > 0xFF，第一道 guard 就挡住了。
  CHECK_FALSE(looksLikeMojibake(kZhouJieLunUtf8));
  CHECK(fixMojibake(kZhouJieLunUtf8) == kZhouJieLunUtf8);
}

TEST_CASE("fix mojibake leaves ascii alone", "[meta][encoding]") {
  CHECK_FALSE(looksLikeMojibake("Bohemian Rhapsody"));
  CHECK(fixMojibake("Bohemian Rhapsody") == "Bohemian Rhapsody");
  CHECK(fixMojibake("") == "");
}

TEST_CASE("fix mojibake leaves western european text alone", "[meta][encoding]") {
  // 这一组全是"合法 Latin-1 文本"，任何一条被改写都是把正确数据改坏。
  // Bjork / Motorhead：重音字母后面跟的是 ASCII，凑不出 GB2312 基本区的字。
  // acao：ç+ã 恰好是一个合法 GBK 对，靠"至少两个汉字"那条 guard 挡住。
  const char* samples[] = {
      "Bj\xc3\xb6rk",                     // Björk
      "M\xc3\xb6t\xc3\xb6rhead",          // Mötörhead
      "a\xc3\xa7\xc3\xa3o",               // ação
      "Gr\xc3\xb6\xc3\x9f\x65",           // Größe
      "Caf\xc3\xa9",                      // Café
      "Ni\xc3\xb1o",                      // Niño
      // 下面两条能过"两个汉字 + 有基本区"那两道：çõ / öß 都是基本区的合法
      // GBK 对，而且各出现两次。靠"孤字夹在字母中间"那条挡住。
      "Can\xc3\xa7\xc3\xb5" "es e Situa\xc3\xa7\xc3\xb5" "es", // Canções e Situações
      "Gr\xc3\xb6\xc3\x9f" "e und Sch\xc3\xb6\xc3\x9f" "e",    // Größe und Schöße
  };
  for (const char* s : samples) {
    INFO(s);
    CHECK(fixMojibake(s) == std::string(s));
  }
}

TEST_CASE("fix mojibake rejects a dangling high byte", "[meta][encoding]") {
  // 单个 0xD6 后面没有尾字节，不是合法 GBK，保持原样。
  auto broken = latin1ToUtf8("\xd6");
  CHECK(fixMojibake(broken) == broken);
}

TEST_CASE("fix mojibake rejects sequences that decode into the private use area",
          "[meta][encoding]") {
  // 0xAAA1 落在 GBK 造字区，真实标签不会用，出现就说明判断本身错了。
  auto broken = latin1ToUtf8("\xaa\xa1\xaa\xa2");
  CHECK(fixMojibake(broken) == broken);
}

TEST_CASE("fix mojibake handles invalid utf8 input by returning it unchanged",
          "[meta][encoding]") {
  // readTags 不会交出非法 UTF-8，但这个函数是公开的，不能因为脏输入就崩。
  std::string garbage("\xff\xfe\x80", 3);
  CHECK(fixMojibake(garbage) == garbage);
}

TEST_CASE("fix tags rewrites every text field independently", "[meta][encoding]") {
  RawTags tags;
  tags.title = latin1ToUtf8(kYueLiangGbk);
  tags.artist = latin1ToUtf8(kZhouJieLunGbk);
  tags.album = "Greatest Hits";      // 纯 ASCII，不该被动
  tags.albumArtist = kZhouJieLunUtf8; // 已经是对的，不该被动
  tags.genre = std::nullopt;

  fixTags(tags);

  CHECK(tags.title == kYueLiangUtf8);
  CHECK(tags.artist == kZhouJieLunUtf8);
  CHECK(tags.album == "Greatest Hits");
  CHECK(tags.albumArtist == kZhouJieLunUtf8);
  CHECK_FALSE(tags.genre.has_value());
}

TEST_CASE("fix tags does not touch numeric fields", "[meta][encoding]") {
  RawTags tags;
  tags.trackNo = 3;
  tags.year = 2003;
  tags.durationMs = 1234;
  fixTags(tags);
  CHECK(tags.trackNo == 3);
  CHECK(tags.year == 2003);
  CHECK(tags.durationMs == 1234);
}

TEST_CASE("GBK table covers both the basic and extension areas", "[meta][encoding]") {
  // 基本区（两字节都 >= 0xA1）和扩展区（尾字节 < 0xA1）各取一个已知映射，
  // 确认生成的表没有整体错位。扩展区单独出现会被 guard 挡掉，所以搭一个基本区的字。
  CHECK(fixMojibake(latin1ToUtf8("\xd6\xd0\xb9\xfa")) ==
        "\xe4\xb8\xad\xe5\x9b\xbd"); // 中国
  // 0x86B4 是扩展区的"喆"(U+5586)，后面跟基本区的"的"(0xb5 0xc4)。
  CHECK(fixMojibake(latin1ToUtf8("\x86\xb4\xb5\xc4")) ==
        "\xe5\x96\x86\xe7\x9a\x84");
}
