// design.md §6.1 标题兜底规则：TITLE -> 文件名（去扩展名、去音轨号）-> 相对路径。
#include <catch2/catch_test_macros.hpp>

#include <optional>
#include <string>

#include "meta/title_fallback.h"

using yinxia::meta::resolveTitle;
using yinxia::meta::stripTrackNumberPrefix;
using yinxia::meta::titleFromPath;

TEST_CASE("strip track number prefix handles common patterns", "[meta][title]") {
  CHECK(stripTrackNumberPrefix("01. Song") == "Song");
  CHECK(stripTrackNumberPrefix("01 - Song") == "Song");
  CHECK(stripTrackNumberPrefix("01-Song") == "Song");
  CHECK(stripTrackNumberPrefix("3_Song") == "Song");
  CHECK(stripTrackNumberPrefix("07 Song") == "Song");
  CHECK(stripTrackNumberPrefix("  02.  Song  ") == "Song");
}

TEST_CASE("strip track number prefix leaves ambiguous names alone", "[meta][title]") {
  // 四位数更像年份或歌名本身。
  CHECK(stripTrackNumberPrefix("1984 Song") == "1984 Song");
  // 三位数 + 纯空格太容易误伤（"100 Years"），只认带分隔符的写法。
  CHECK(stripTrackNumberPrefix("100 Years") == "100 Years");
  CHECK(stripTrackNumberPrefix("100. Years") == "Years");
  // 数字紧贴文字，说不清是不是音轨号。
  CHECK(stripTrackNumberPrefix("01Song") == "01Song");
  // 剥完就空了，那它本身就是标题。
  CHECK(stripTrackNumberPrefix("01") == "01");
  CHECK(stripTrackNumberPrefix("01.") == "01.");
  CHECK(stripTrackNumberPrefix("Song") == "Song");
  CHECK(stripTrackNumberPrefix("") == "");
}

TEST_CASE("title from path strips directories and extension", "[meta][title]") {
  CHECK(titleFromPath("a.mp3") == "a");
  CHECK(titleFromPath("Artist/Album/05 - Song.flac") == "Song");
  CHECK(titleFromPath("Artist/Album/Song.name.with.dots.mp3") == "Song.name.with.dots");
  // 没有扩展名也能用。
  CHECK(titleFromPath("sub/Song") == "Song");
}

TEST_CASE("title from path falls back to the full relative path", "[meta][title]") {
  // 前导点不当扩展名切，".mp3" 整个就是文件名。
  CHECK(titleFromPath("sub/.mp3") == ".mp3");
  // 真的剥不出任何东西时（路径以分隔符结尾），退回整条相对路径，
  // 至少还能看出是哪一条记录。
  CHECK(titleFromPath("sub/") == "sub/");
}

TEST_CASE("resolve title prefers the tag", "[meta][title]") {
  CHECK(resolveTitle(std::optional<std::string>("Real Title"), "01 - Wrong.mp3") == "Real Title");
  CHECK(resolveTitle(std::optional<std::string>("  Padded  "), "x.mp3") == "Padded");
}

TEST_CASE("resolve title falls back when the tag is missing or blank", "[meta][title]") {
  CHECK(resolveTitle(std::nullopt, "01 - Song.mp3") == "Song");
  CHECK(resolveTitle(std::optional<std::string>(""), "01 - Song.mp3") == "Song");
  CHECK(resolveTitle(std::optional<std::string>("   "), "01 - Song.mp3") == "Song");
}
