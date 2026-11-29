// design.md §14.5 / §6.2 的封面优先级。
#include <catch2/catch_test_macros.hpp>

#include <filesystem>
#include <fstream>
#include <string>

#include "audio_fixture.h"
#include "cover/cover_extractor.h"
#include "ffi_test_util.h"
#include "image_fixture.h"

using namespace yinxia::cover;
namespace fs = std::filesystem;

TEST_CASE("sniff image format recognizes the formats we accept", "[cover]") {
  CHECK(sniffImageFormat(yxtest::makePng(4, 4)) == ImageFormat::Png);
  CHECK(sniffImageFormat(std::string("\xFF\xD8\xFF\xE0", 4)) == ImageFormat::Jpeg);
  CHECK(sniffImageFormat(std::string("RIFF\x10\x00\x00\x00WEBPVP8 ", 16)) == ImageFormat::Webp);
  CHECK(sniffImageFormat("GIF89a....") == ImageFormat::Gif);
}

TEST_CASE("sniff image format rejects things that are not images", "[cover]") {
  CHECK_FALSE(sniffImageFormat("").has_value());
  CHECK_FALSE(sniffImageFormat("<!DOCTYPE html>").has_value()); // 下载失败拿到的错误页
  CHECK_FALSE(sniffImageFormat(std::string("\xFF\xD8", 2)).has_value()); // 只有半个 SOI
  // "BM" 开头但长度字段对不上的，不算 BMP。
  CHECK_FALSE(sniffImageFormat(std::string("BM\x99\x99\x99\x99", 6)).has_value());
}

TEST_CASE("extension and mime strings line up with the format enum", "[cover]") {
  CHECK(extensionFor(ImageFormat::Jpeg) == "jpg");
  CHECK(mimeFor(ImageFormat::Png) == "image/png");
  CHECK(extensionFor(ImageFormat::Webp) == "webp");
}

TEST_CASE("sidecar lookup finds cover art next to the audio file", "[cover]") {
  yxtest::TempDir dir;
  const auto audio = dir.path / "album" / "01.wav";
  yxtest::writeWav(audio);
  const auto png = yxtest::makePng(8, 8);
  yxtest::writeBytes(dir.path / "album" / "cover.png", png);

  auto found = findSidecar(audio);
  REQUIRE(found.has_value());
  CHECK(found->source == CoverSource::Sidecar);
  CHECK(found->format == ImageFormat::Png);
  CHECK(found->bytes == png);
  CHECK(found->sidecarPath.filename() == "cover.png");
}

TEST_CASE("sidecar lookup is case insensitive", "[cover]") {
  // Linux 上 exists("folder.jpg") 找不到 "Folder.PNG"，所以实现是列目录再比对。
  yxtest::TempDir dir;
  const auto audio = dir.path / "01.wav";
  yxtest::writeWav(audio);
  yxtest::writeBytes(dir.path / "Folder.PNG", yxtest::makePng(6, 6));

  auto found = findSidecar(audio);
  REQUIRE(found.has_value());
  CHECK(found->sidecarPath.filename() == "Folder.PNG");
}

TEST_CASE("sidecar lookup prefers cover over folder over album", "[cover]") {
  yxtest::TempDir dir;
  const auto audio = dir.path / "01.wav";
  yxtest::writeWav(audio);
  yxtest::writeBytes(dir.path / "album.png", yxtest::makePng(4, 4));
  yxtest::writeBytes(dir.path / "folder.png", yxtest::makePng(5, 5));

  auto found = findSidecar(audio);
  REQUIRE(found.has_value());
  CHECK(found->sidecarPath.filename() == "folder.png");

  yxtest::writeBytes(dir.path / "cover.png", yxtest::makePng(6, 6));
  found = findSidecar(audio);
  REQUIRE(found.has_value());
  CHECK(found->sidecarPath.filename() == "cover.png");
}

TEST_CASE("sidecar lookup ignores unrelated images and non images", "[cover]") {
  yxtest::TempDir dir;
  const auto audio = dir.path / "01.wav";
  yxtest::writeWav(audio);
  yxtest::writeBytes(dir.path / "booklet.png", yxtest::makePng(4, 4));
  yxtest::writeBytes(dir.path / "cover.txt", "not an image");
  CHECK_FALSE(findSidecar(audio).has_value());
}

TEST_CASE("sidecar lookup rejects a file whose extension lies", "[cover]") {
  // 下封面下到一半拿了个 HTML 错误页存成 cover.jpg，真实世界里相当常见。
  yxtest::TempDir dir;
  const auto audio = dir.path / "01.wav";
  yxtest::writeWav(audio);
  yxtest::writeBytes(dir.path / "cover.jpg", "<html>404</html>");
  CHECK_FALSE(findSidecar(audio).has_value());
}

TEST_CASE("sidecar lookup on a missing directory yields nothing", "[cover]") {
  CHECK_FALSE(findSidecar("Z:/no/such/dir/01.wav").has_value());
}

#ifndef YINXIA_NO_TAGLIB

TEST_CASE("embedded extraction is available when taglib is linked", "[cover]") {
  CHECK(embeddedExtractionAvailable());
}

TEST_CASE("embedded extraction reads the picture written into the file", "[cover]") {
  yxtest::TempDir dir;
  const auto audio = dir.path / "01.wav";
  yxtest::writeWav(audio);
  const auto png = yxtest::makePng(12, 12);
  REQUIRE(yxtest::embedPicture(audio, png));

  auto found = extractEmbedded(audio);
  REQUIRE(found.has_value());
  CHECK(found->source == CoverSource::Embedded);
  CHECK(found->format == ImageFormat::Png);
  CHECK(found->bytes == png);
  CHECK(found->sidecarPath.empty());
}

TEST_CASE("embedded extraction trusts the magic bytes over the declared mime type",
          "[cover]") {
  // 标签里写 image/jpeg、内容其实是 PNG：这种文件多得是，以内容为准。
  yxtest::TempDir dir;
  const auto audio = dir.path / "01.wav";
  yxtest::writeWav(audio);
  REQUIRE(yxtest::embedPicture(audio, yxtest::makePng(8, 8), "image/jpeg"));

  auto found = extractEmbedded(audio);
  REQUIRE(found.has_value());
  CHECK(found->format == ImageFormat::Png);
}

TEST_CASE("embedded extraction skips a picture that is not a real image", "[cover]") {
  yxtest::TempDir dir;
  const auto audio = dir.path / "01.wav";
  yxtest::writeWav(audio);
  REQUIRE(yxtest::embedPicture(audio, "definitely not an image"));
  CHECK_FALSE(extractEmbedded(audio).has_value());
}

TEST_CASE("embedded extraction finds nothing in a file without pictures", "[cover]") {
  yxtest::TempDir dir;
  const auto audio = dir.path / "01.wav";
  yxtest::writeWav(audio);
  CHECK_FALSE(extractEmbedded(audio).has_value());
}

TEST_CASE("extract prefers the embedded picture over the sidecar file", "[cover]") {
  yxtest::TempDir dir;
  const auto audio = dir.path / "01.wav";
  yxtest::writeWav(audio);
  const auto embedded = yxtest::makePng(10, 10);
  const auto sidecar = yxtest::makePng(20, 20);
  REQUIRE(yxtest::embedPicture(audio, embedded));
  yxtest::writeBytes(dir.path / "cover.png", sidecar);

  auto found = extract(audio);
  REQUIRE(found.has_value());
  CHECK(found->source == CoverSource::Embedded);
  CHECK(found->bytes == embedded);
}

#endif // YINXIA_NO_TAGLIB

TEST_CASE("extract falls back to the sidecar when there is no embedded picture",
          "[cover]") {
  // 这一条在 YINXIA_NO_TAGLIB 下同样成立：找同目录图片不需要 TagLib。
  yxtest::TempDir dir;
  const auto audio = dir.path / "01.wav";
  yxtest::writeWav(audio);
  const auto sidecar = yxtest::makePng(16, 16);
  yxtest::writeBytes(dir.path / "cover.png", sidecar);

  auto found = extract(audio);
  REQUIRE(found.has_value());
  CHECK(found->source == CoverSource::Sidecar);
  CHECK(found->bytes == sidecar);
}

TEST_CASE("extract yields nothing when there is no cover at all", "[cover]") {
  yxtest::TempDir dir;
  const auto audio = dir.path / "01.wav";
  yxtest::writeWav(audio);
  CHECK_FALSE(extract(audio).has_value());
}
