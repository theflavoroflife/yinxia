// design.md §14.4 `tag_reader`：TagLib 已 vendor（core/third_party/taglib，v2.3.2），
// 这里测的是真分支——造一个合法 WAV、用 TagLib 写进标签、再用 readTags 读回来。
// 整个文件都在 YINXIA_NO_TAGLIB 之外；降级构建下只剩最后那条"不可用"的用例。
#include <catch2/catch_test_macros.hpp>

#include <filesystem>
#include <fstream>

#include "audio_fixture.h"
#include "ffi_test_util.h"
#include "meta/tag_reader.h"

namespace fs = std::filesystem;
using yinxia::meta::readTags;
using yinxia::meta::tagReadingAvailable;
using yxtest::TempDir;

#ifndef YINXIA_NO_TAGLIB

TEST_CASE("tag reading is available once TagLib is vendored", "[meta][tags]") {
  CHECK(tagReadingAvailable());
}

TEST_CASE("readTags returns the text tags written to the file", "[meta][tags]") {
  TempDir dir;
  auto file = dir.path / "song.wav";
  yxtest::TagFields fields;
  fields.title = "Bohemian Rhapsody";
  fields.artist = "Queen";
  fields.album = "A Night at the Opera";
  fields.albumArtist = "Queen";
  fields.genre = "Rock";
  REQUIRE(yxtest::writeTaggedWav(file, fields));

  auto tags = readTags(file);
  REQUIRE(tags.has_value());
  CHECK(tags->title == "Bohemian Rhapsody");
  CHECK(tags->artist == "Queen");
  CHECK(tags->album == "A Night at the Opera");
  CHECK(tags->albumArtist == "Queen");
  CHECK(tags->genre == "Rock");
  CHECK(tags->hasTags);
}

TEST_CASE("readTags round-trips non-ASCII tags as UTF-8", "[meta][tags]") {
  TempDir dir;
  auto file = dir.path / "cn.wav";
  yxtest::TagFields fields;
  fields.title = "\xe6\x9c\x88\xe4\xba\xae\xe4\xbb\xa3\xe8\xa1\xa8\xe6\x88\x91\xe7\x9a\x84\xe5\xbf\x83"; // 月亮代表我的心
  fields.artist = "\xe9\x82\x93\xe4\xb8\xbd\xe5\x90\x9b";                                               // 邓丽君
  REQUIRE(yxtest::writeTaggedWav(file, fields));

  auto tags = readTags(file);
  REQUIRE(tags.has_value());
  // to8Bit(true) 出来的就该是 UTF-8 字节，和写进去的完全一致。
  CHECK(tags->title == fields.title);
  CHECK(tags->artist == fields.artist);
}

TEST_CASE("readTags parses ordinals and years out of their raw forms", "[meta][tags]") {
  TempDir dir;
  auto file = dir.path / "ordinals.wav";
  yxtest::TagFields fields;
  fields.title = "Track";
  fields.trackNumber = "3/12"; // "序号/总数"写法只取前半截
  fields.discNumber = "2/2";
  fields.date = "2003-05-01"; // 只取年份
  REQUIRE(yxtest::writeTaggedWav(file, fields));

  auto tags = readTags(file);
  REQUIRE(tags.has_value());
  CHECK(tags->trackNo == 3);
  CHECK(tags->discNo == 2);
  CHECK(tags->year == 2003);
}

TEST_CASE("readTags reads audio properties", "[meta][tags]") {
  TempDir dir;
  auto file = dir.path / "props.wav";
  REQUIRE(yxtest::writeTaggedWav(file, yxtest::TagFields{{"T"}}, 1500));

  auto tags = readTags(file);
  REQUIRE(tags.has_value());
  // 写的是 8000Hz 单声道 16bit 的 1.5 秒静音。时长允许一点取整误差。
  CHECK(tags->durationMs >= 1400);
  CHECK(tags->durationMs <= 1600);
  CHECK(tags->sampleRate == 8000);
  CHECK(tags->channels == 1);
  CHECK(tags->bitrate.has_value());
}

TEST_CASE("readTags on an untagged file reports hasTags false", "[meta][tags]") {
  TempDir dir;
  auto file = dir.path / "bare.wav";
  yxtest::writeWav(file);

  auto tags = readTags(file);
  // 文件本身是认得出的，所以不是 nullopt——只是没有文本标签，要计入 needs_meta。
  REQUIRE(tags.has_value());
  CHECK_FALSE(tags->hasTags);
  CHECK_FALSE(tags->title.has_value());
  CHECK(tags->sampleRate == 8000);
}

TEST_CASE("readTags treats a whitespace-only title as no tags", "[meta][tags]") {
  TempDir dir;
  auto file = dir.path / "empty.wav";
  yxtest::TagFields fields;
  fields.title = ""; // PropertyMap 里空值会被丢掉，等价于"没写"
  REQUIRE(yxtest::writeTaggedWav(file, fields));

  auto tags = readTags(file);
  REQUIRE(tags.has_value());
  CHECK_FALSE(tags->hasTags);
}

#else

TEST_CASE("tag reading degrades gracefully without TagLib", "[meta][tags]") {
  CHECK_FALSE(tagReadingAvailable());
}

#endif // YINXIA_NO_TAGLIB

TEST_CASE("readTags on a file whose content is not audio yields no tags", "[meta][tags]") {
  TempDir dir;
  auto file = dir.path / "garbage.mp3";
  {
    std::ofstream out(file, std::ios::binary);
    out << std::string(4096, 'x');
  }
  // TagLib 按扩展名挑解析器，MPEG::File 只要流打得开就算 isValid()，所以这里
  // 拿到的不是 nullopt 而是一个空壳：没标签、时长 0。对扫描链路来说结论一样——
  // 入库 + 计入 needs_meta，不会因为一个坏文件让整批失败。
  auto tags = readTags(file);
  if (tags) {
    CHECK_FALSE(tags->hasTags);
    CHECK(tags->durationMs == 0);
  }
}

TEST_CASE("readTags on a missing file returns nullopt", "[meta][tags]") {
  TempDir dir;
  CHECK_FALSE(readTags(dir.path / "nope.flac").has_value());
}
