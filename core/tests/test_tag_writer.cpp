// design.md §6.5 "完成后：TagLib 写入完整标签 + 内嵌封面" 的写回那一半。
//
// 和 test_tag_reader 一样走真分支：造一个合法 WAV，用 writeTags 写进去，再用
// readTags / cover_extractor 读回来——断言的是"读写两边对得上"，而不是 TagLib
// 内部长什么样。整个文件在 YINXIA_NO_TAGLIB 之外；降级构建下只剩"不可用"那条。
#include <catch2/catch_test_macros.hpp>

#include <filesystem>
#include <fstream>

#include "audio_fixture.h"
#include "cover/cover_extractor.h"
#include "ffi_test_util.h"
#include "image_fixture.h"
#include "meta/tag_reader.h"
#include "meta/tag_writer.h"

namespace fs = std::filesystem;
using yinxia::meta::readTags;
using yinxia::meta::TagEdit;
using yinxia::meta::tagWritingAvailable;
using yinxia::meta::WriteOutcome;
using yinxia::meta::writeTags;
using yxtest::TempDir;

#ifndef YINXIA_NO_TAGLIB

TEST_CASE("tag writing is available once TagLib is vendored", "[meta][tags]") {
  CHECK(tagWritingAvailable());
}

TEST_CASE("writeTags fills in the fields a bare file is missing", "[meta][tags]") {
  TempDir dir;
  const auto file = dir.path / "bare.wav";
  yxtest::writeWav(file);

  TagEdit edit;
  edit.title = "\xe6\x9c\x88\xe4\xba\xae\xe4\xbb\xa3\xe8\xa1\xa8\xe6\x88\x91\xe7\x9a\x84\xe5\xbf\x83"; // 月亮代表我的心
  edit.artist = "\xe9\x82\x93\xe4\xb8\xbd\xe5\x90\x9b";                                               // 邓丽君
  edit.album = "\xe5\xb2\x9b\xe5\x9b\xbd\xe4\xb9\x8b\xe6\x83\x85";                                    // 岛国之情
  edit.genre = "Pop";
  edit.trackNo = 3;
  edit.discNo = 2;
  edit.year = 1977;

  const auto result = writeTags(file, edit);
  CHECK(result.outcome == WriteOutcome::Written);
  CHECK(result.ok());

  auto tags = readTags(file);
  REQUIRE(tags.has_value());
  // 非 ASCII 要原样 round-trip：写进去是 UTF-8，读出来也得是同样的字节。
  CHECK(tags->title == edit.title);
  CHECK(tags->artist == edit.artist);
  CHECK(tags->album == edit.album);
  CHECK(tags->genre == "Pop");
  CHECK(tags->trackNo == 3);
  CHECK(tags->discNo == 2);
  CHECK(tags->year == 1977);
  CHECK(tags->hasTags);
}

TEST_CASE("writeTags leaves what the file already has alone", "[meta][tags]") {
  // 默认只补缺的。服务器上那个文件的标签是上传者本人写的，通常比曲源 API 的
  // 摘要字段更细，没有理由拿后者去盖掉它。
  TempDir dir;
  const auto file = dir.path / "tagged.wav";
  yxtest::TagFields original;
  original.title = "Original Title";
  original.artist = "Original Artist";
  REQUIRE(yxtest::writeTaggedWav(file, original));

  TagEdit edit;
  edit.title = "From The API";
  edit.artist = "From The API";
  edit.album = "From The API"; // 这一项文件里没有，该补上

  CHECK(writeTags(file, edit).outcome == WriteOutcome::Written);

  auto tags = readTags(file);
  REQUIRE(tags.has_value());
  CHECK(tags->title == "Original Title");
  CHECK(tags->artist == "Original Artist");
  CHECK(tags->album == "From The API");
}

TEST_CASE("writeTags overwrites everything when told to", "[meta][tags]") {
  TempDir dir;
  const auto file = dir.path / "tagged.wav";
  yxtest::TagFields original;
  original.title = "Original Title";
  original.artist = "Original Artist";
  REQUIRE(yxtest::writeTaggedWav(file, original));

  TagEdit edit;
  edit.title = "From The API";
  edit.artist = "From The API";
  edit.overwriteExisting = true;

  CHECK(writeTags(file, edit).outcome == WriteOutcome::Written);

  auto tags = readTags(file);
  REQUIRE(tags.has_value());
  CHECK(tags->title == "From The API");
  CHECK(tags->artist == "From The API");
}

TEST_CASE("writeTags does not rewrite a file that already matches", "[meta][tags]") {
  // TagLib 的 save() 重写整个文件。一张专辑十几首歌、每首都无谓地重写一遍，
  // 在机械硬盘上是看得见的——所以"没有一项要改"必须短路掉。
  TempDir dir;
  const auto file = dir.path / "same.wav";
  yxtest::TagFields original;
  original.title = "Same";
  original.artist = "Same";
  REQUIRE(yxtest::writeTaggedWav(file, original));
  const auto before = fs::last_write_time(file);

  TagEdit edit;
  edit.title = "Same";
  edit.artist = "Same";
  edit.overwriteExisting = true; // 即使允许覆盖，值一样也不该动文件

  CHECK(writeTags(file, edit).outcome == WriteOutcome::Unchanged);
  CHECK(yxtest::sameFileTime(fs::last_write_time(file), before));
}

TEST_CASE("writeTags tells apart leave-alone from clear", "[meta][tags]") {
  // optional 的三种状态：nullopt = 不动，空串 = 删掉，非空 = 写成它。
  TempDir dir;
  const auto file = dir.path / "clear.wav";
  yxtest::TagFields original;
  original.title = "Keep Me";
  original.album = "Drop Me";
  original.genre = "Rock";
  REQUIRE(yxtest::writeTaggedWav(file, original));

  TagEdit edit;
  edit.album = "";               // 明确要求清掉
  edit.overwriteExisting = true; // 清空也要先过"允许覆盖"这一关
  // title / genre 都是 nullopt，不动

  CHECK(writeTags(file, edit).outcome == WriteOutcome::Written);

  auto tags = readTags(file);
  REQUIRE(tags.has_value());
  CHECK(tags->title == "Keep Me");
  CHECK(tags->genre == "Rock");
  CHECK_FALSE(tags->album.has_value());
}

TEST_CASE("clearing a field is still blocked without overwriteExisting", "[meta][tags]") {
  // 否则"曲源没给专辑名"会把文件里本来好好的专辑名删掉——那比不写还糟。
  TempDir dir;
  const auto file = dir.path / "keep.wav";
  yxtest::TagFields original;
  original.album = "Precious";
  REQUIRE(yxtest::writeTaggedWav(file, original));

  TagEdit edit;
  edit.album = "";
  CHECK(writeTags(file, edit).outcome == WriteOutcome::Unchanged);
  CHECK(readTags(file)->album == "Precious");
}

TEST_CASE("writeTags embeds a cover the extractor can read back", "[meta][tags][cover]") {
  TempDir dir;
  const auto file = dir.path / "cover.wav";
  yxtest::writeWav(file);

  const std::string png = yxtest::makePng(8, 8);
  TagEdit edit;
  edit.title = "With Art";
  edit.coverBytes = png;
  edit.coverMime = "image/png";

  CHECK(writeTags(file, edit).outcome == WriteOutcome::Written);

  auto embedded = yinxia::cover::extractEmbedded(file);
  REQUIRE(embedded.has_value());
  CHECK(embedded->format == yinxia::cover::ImageFormat::Png);
  CHECK(embedded->bytes == png);
}

TEST_CASE("an existing cover survives unless overwrite is asked for", "[meta][tags][cover]") {
  // 文件里那张通常是完整尺寸的专辑图，API 给的那张经常只是个列表缩略图。
  TempDir dir;
  const auto file = dir.path / "has_cover.wav";
  yxtest::writeWav(file);
  const std::string big = yxtest::makePng(16, 16);
  REQUIRE(yxtest::embedPicture(file, big));

  const std::string small = yxtest::makePng(4, 4);
  TagEdit edit;
  edit.coverBytes = small;
  edit.coverMime = "image/png";

  CHECK(writeTags(file, edit).outcome == WriteOutcome::Unchanged);
  CHECK(yinxia::cover::extractEmbedded(file)->bytes == big);

  edit.overwriteExisting = true;
  CHECK(writeTags(file, edit).outcome == WriteOutcome::Written);
  CHECK(yinxia::cover::extractEmbedded(file)->bytes == small);
}

TEST_CASE("a cover alone is enough to count as a change", "[meta][tags][cover]") {
  // 文字标签一项都没动时也要存盘，否则"只补封面"这条路会被 Unchanged 短路掉。
  TempDir dir;
  const auto file = dir.path / "only_cover.wav";
  yxtest::TagFields original;
  original.title = "Already Named";
  REQUIRE(yxtest::writeTaggedWav(file, original));

  TagEdit edit;
  edit.title = "Already Named"; // 一样，不构成改动
  edit.coverBytes = yxtest::makePng(6, 6);

  CHECK(writeTags(file, edit).outcome == WriteOutcome::Written);
  CHECK(yinxia::cover::extractEmbedded(file).has_value());
}

TEST_CASE("an empty edit never touches the file", "[meta][tags]") {
  TempDir dir;
  const auto file = dir.path / "untouched.wav";
  yxtest::writeWav(file);
  const auto before = fs::last_write_time(file);

  CHECK(writeTags(file, TagEdit{}).outcome == WriteOutcome::Unchanged);
  CHECK(yxtest::sameFileTime(fs::last_write_time(file), before));
}

#else

TEST_CASE("tag writing degrades gracefully without TagLib", "[meta][tags]") {
  CHECK_FALSE(tagWritingAvailable());
  TempDir dir;
  const auto file = dir.path / "song.wav";
  yxtest::writeWav(file);

  TagEdit edit;
  edit.title = "Nope";
  const auto result = writeTags(file, edit);
  // Unsupported 不是 Failed：下载链路照常走完，只是标签这一步什么都没做。
  CHECK(result.outcome == WriteOutcome::Unsupported);
  CHECK_FALSE(result.ok());
  CHECK_FALSE(result.errorMessage.empty());
}

#endif // YINXIA_NO_TAGLIB

TEST_CASE("writeTags on a missing file does not throw", "[meta][tags]") {
  TempDir dir;
  const auto result = writeTags(dir.path / "nope.flac", TagEdit{});
  CHECK_FALSE(result.ok());
  CHECK_FALSE(result.errorMessage.empty());
}
