// design.md §14.4 track_builder：RawTags + stat -> db::ScanTrackInput。
#include <catch2/catch_test_macros.hpp>

#include <optional>
#include <string>

#include "meta/track_builder.h"

using yinxia::meta::buildTrack;
using yinxia::meta::RawTags;
using yinxia::scan::FileEntry;

namespace {

FileEntry sampleFile(std::string path = "Artist/Album/03 - Song.flac") {
  FileEntry f;
  f.relativePath = std::move(path);
  f.size = 12345;
  f.mtime = 1700000000;
  return f;
}

RawTags fullTags() {
  RawTags t;
  t.title = "Real Title";
  t.artist = "Real Artist";
  t.album = "Real Album";
  t.albumArtist = "Various Artists";
  t.genre = "Rock";
  t.trackNo = 3;
  t.discNo = 1;
  t.year = 2003;
  t.durationMs = 215000;
  t.bitrate = 900;
  t.sampleRate = 44100;
  t.channels = 2;
  t.hasTags = true;
  return t;
}

} // namespace

TEST_CASE("track builder copies tags through", "[meta][builder]") {
  auto out = buildTrack("r1", sampleFile(), fullTags());

  CHECK(out.input.rootId == "r1");
  CHECK(out.input.path == "Artist/Album/03 - Song.flac");
  CHECK(out.input.title == "Real Title");
  CHECK(out.input.artist == "Real Artist");
  CHECK(out.input.album == "Real Album");
  CHECK(out.input.albumArtist == "Various Artists");
  REQUIRE(out.input.genre.has_value());
  CHECK(*out.input.genre == "Rock");
  CHECK(out.input.trackNo == 3);
  CHECK(out.input.discNo == 1);
  CHECK(out.input.year == 2003);
  CHECK(out.input.durationMs == 215000);
  CHECK(out.input.bitrate == 900);
  CHECK(out.input.sampleRate == 44100);
  CHECK(out.input.channels == 2);
  CHECK(out.input.size == 12345);
  CHECK(out.input.mtime == 1700000000);
  REQUIRE(out.input.format.has_value());
  CHECK(*out.input.format == "flac");
  CHECK_FALSE(out.needsMeta);
}

TEST_CASE("track builder falls back to the filename without tags", "[meta][builder]") {
  auto out = buildTrack("r1", sampleFile(), std::nullopt);

  CHECK(out.input.title == "Song");
  CHECK(out.input.artist.empty());
  CHECK(out.input.album.empty());
  CHECK(out.input.durationMs == 0);
  CHECK_FALSE(out.input.bitrate.has_value());
  // TagLib 不可用或文件读不出标签时，这首歌要计入 needs_meta。
  CHECK(out.needsMeta);
}

TEST_CASE("track builder flags empty tag sets as needing meta", "[meta][builder]") {
  RawTags empty;
  empty.durationMs = 1000;
  empty.hasTags = false;

  auto out = buildTrack("r1", sampleFile(), empty);
  CHECK(out.input.title == "Song");
  CHECK(out.input.durationMs == 1000);
  CHECK(out.needsMeta);
}

TEST_CASE("track builder backfills album artist from artist", "[meta][builder]") {
  auto tags = fullTags();
  tags.albumArtist.reset();
  auto out = buildTrack("r1", sampleFile(), tags);
  CHECK(out.input.albumArtist == "Real Artist");

  tags.albumArtist = "";
  CHECK(buildTrack("r1", sampleFile(), tags).input.albumArtist == "Real Artist");
}

TEST_CASE("track builder drops implausible audio properties", "[meta][builder]") {
  auto tags = fullTags();

  SECTION("negative duration") {
    tags.durationMs = -1;
    CHECK(buildTrack("r1", sampleFile(), tags).input.durationMs == 0);
  }
  SECTION("duration beyond 24h") {
    tags.durationMs = 25LL * 60 * 60 * 1000;
    CHECK(buildTrack("r1", sampleFile(), tags).input.durationMs == 0);
  }
  SECTION("non-positive rates") {
    tags.bitrate = 0;
    tags.sampleRate = -44100;
    tags.channels = 0;
    tags.year = 0;
    tags.trackNo = 0;
    auto out = buildTrack("r1", sampleFile(), tags);
    CHECK_FALSE(out.input.bitrate.has_value());
    CHECK_FALSE(out.input.sampleRate.has_value());
    CHECK_FALSE(out.input.channels.has_value());
    CHECK_FALSE(out.input.year.has_value());
    CHECK_FALSE(out.input.trackNo.has_value());
  }
}

TEST_CASE("track builder lowercases the format extension", "[meta][builder]") {
  CHECK(*buildTrack("r1", sampleFile("A/B.MP3"), std::nullopt).input.format == "mp3");
  CHECK_FALSE(buildTrack("r1", sampleFile("noext"), std::nullopt).input.format.has_value());
}

TEST_CASE("track builder keeps an empty genre out of the row", "[meta][builder]") {
  auto tags = fullTags();
  tags.genre = "";
  CHECK_FALSE(buildTrack("r1", sampleFile(), tags).input.genre.has_value());
}
