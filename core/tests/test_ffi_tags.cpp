// FR-1.9 手动编辑标签（library.tracks.updateTags）：真扫一个 WAV 进库，改标签，
// 验四件事——文件里真写了（TagLib 读回来）、库里同步改了、change_log 带快照、
// library.changed 发了。再验三态（不动 / 改 / 清）、只改库、整专辑、写失败整批不落库。
//
// 注意：TEST_CASE 名字一律 ASCII（design.md §16.7 第 4 条踩坑记录）。
#ifndef YINXIA_NO_TAGLIB
#include <catch2/catch_test_macros.hpp>

#include <chrono>
#include <filesystem>
#include <string>
#include <thread>

#include "audio_fixture.h"
#include "ffi_test_util.h"
#include "meta/tag_reader.h"

namespace fs = std::filesystem;
using nlohmann::json;
using yxtest::Ctx;
using yxtest::data;
using yxtest::errorCode;
using yxtest::EventSink;
using yxtest::openCtx;
using yxtest::TempDir;

namespace {

json waitForScanDone(yx_ctx* ctx, int timeoutMs = 10000) {
  using namespace std::chrono;
  auto deadline = steady_clock::now() + milliseconds(timeoutMs);
  while (steady_clock::now() < deadline) {
    auto status = data(ctx, "library.scan.status");
    if (!status["running"].get<bool>()) return status;
    std::this_thread::sleep_for(milliseconds(5));
  }
  FAIL("scan did not finish within the timeout");
  return json::object();
}

// 建一个带 root 的库并扫完 [music]；返回 track id（按文件名找）。
std::string scanOne(Ctx& ctx, const TempDir& dir, const fs::path& music, EventSink& sink) {
  openCtx(ctx, dir, sink);
  data(ctx.ptr, "library.addRoot", json{{"path", music.string()}}.dump());
  data(ctx.ptr, "library.scan.start");
  waitForScanDone(ctx.ptr);
  auto tracks = data(ctx.ptr, "library.tracks.query", json{{"limit", 50}}.dump());
  REQUIRE(tracks["items"].size() >= 1);
  return tracks["items"][0]["id"].get<std::string>();
}

json track(yx_ctx* ctx, const std::string& id) {
  return data(ctx, "library.tracks.get", json{{"id", id}}.dump())["track"];
}

json lastTracksChange(yx_ctx* ctx) {
  auto changes = data(ctx, "sync.changes",
                      json{{"entities", json::array({"tracks"})}, {"limit", 50}}.dump());
  REQUIRE_FALSE(changes["changes"].empty());
  return changes["changes"].back();
}

} // namespace

TEST_CASE("updateTags writes the file and the row, logs a snapshot and notifies", "[ffi][tags]") {
  TempDir dir;
  const auto music = dir.path / "music";
  fs::create_directories(music);
  const auto file = music / "song.wav";
  yxtest::writeWav(file);

  Ctx ctx;
  EventSink sink;
  auto id = scanOne(ctx, dir, music, sink);
  REQUIRE(track(ctx.ptr, id)["title"] == "song"); // 文件名兜底

  auto res = data(ctx.ptr, "library.tracks.updateTags",
                  json{{"ids", json::array({json(id)})},
                       {"title", "\xe6\x96\xb0\xe6\xa0\x87\xe9\xa2\x98"}, // 新标题
                       {"artist", "\xe9\x82\x93\xe4\xb8\xbd\xe5\x90\x9b"}, // 邓丽君
                       {"album", "\xe5\xb2\x9b\xe5\x9b\xbd\xe4\xb9\x8b\xe6\x83\x85"}, // 岛国之情
                       {"trackNo", 3},
                       {"discNo", 2},
                       {"year", 1977},
                       {"genre", "Pop"}}
                      .dump());
  REQUIRE(res["items"].size() == 1);
  CHECK(res["items"][0]["fileWritten"] == true);

  auto t = track(ctx.ptr, id);
  CHECK(t["title"] == "\xe6\x96\xb0\xe6\xa0\x87\xe9\xa2\x98");
  CHECK(t["artist"] == "\xe9\x82\x93\xe4\xb8\xbd\xe5\x90\x9b");
  CHECK(t["album"] == "\xe5\xb2\x9b\xe5\x9b\xbd\xe4\xb9\x8b\xe6\x83\x85");
  CHECK(t["trackNo"] == 3);
  CHECK(t["discNo"] == 2);
  CHECK(t["year"] == 1977);
  CHECK(t["genre"] == "Pop");
  CHECK(t["rev"] == 1);

  // 文件里真的写了：TagLib 读回来。
  auto tags = yinxia::meta::readTags(file);
  REQUIRE(tags.has_value());
  CHECK(tags->title == std::optional<std::string>("新标题"));
  CHECK(tags->artist == std::optional<std::string>("邓丽君"));
  CHECK(tags->trackNo == std::optional<int64_t>(3));
  CHECK(tags->year == std::optional<int64_t>(1977));

  // 临时副本没留下。
  size_t files = 0;
  for (const auto& e : fs::directory_iterator(music)) {
    (void)e;
    ++files;
  }
  CHECK(files == 1);

  // change_log 快照带改后的标签列；library.changed 发了。
  auto change = lastTracksChange(ctx.ptr);
  CHECK(change["entityId"] == id);
  CHECK(change["payload"]["title"] == "\xe6\x96\xb0\xe6\xa0\x87\xe9\xa2\x98");
  CHECK(change["payload"]["trackNo"] == 3);
  CHECK_FALSE(sink.ofType("library.changed").empty());
}

TEST_CASE("updateTags: absent keys stay, empty string / null clear", "[ffi][tags]") {
  TempDir dir;
  const auto music = dir.path / "music";
  fs::create_directories(music);
  const auto file = music / "song.wav";
  yxtest::writeWav(file);
  Ctx ctx;
  EventSink sink;
  auto id = scanOne(ctx, dir, music, sink);
  data(ctx.ptr, "library.tracks.updateTags",
       json{{"ids", json::array({json(id)})}, {"title", "Keep me"}, {"genre", "Jazz"}, {"trackNo", 7}}.dump());

  // 只给 genre / trackNo：title 不动；空串清风格，null 清音轨号。
  data(ctx.ptr, "library.tracks.updateTags",
       json{{"ids", json::array({json(id)})}, {"genre", ""}, {"trackNo", nullptr}}.dump());
  auto t = track(ctx.ptr, id);
  CHECK(t["title"] == "Keep me");
  CHECK(t["genre"].is_null());
  CHECK(t["trackNo"].is_null());
  auto tags = yinxia::meta::readTags(file);
  REQUIRE(tags.has_value());
  CHECK_FALSE(tags->genre.has_value());
  CHECK_FALSE(tags->trackNo.has_value());
  CHECK(tags->title == std::optional<std::string>("Keep me"));
}

TEST_CASE("updateTags with writeFile=false only touches the library", "[ffi][tags]") {
  TempDir dir;
  const auto music = dir.path / "music";
  fs::create_directories(music);
  const auto file = music / "song.wav";
  yxtest::writeWav(file);
  Ctx ctx;
  EventSink sink;
  auto id = scanOne(ctx, dir, music, sink);
  auto res = data(ctx.ptr, "library.tracks.updateTags",
                  json{{"ids", json::array({json(id)})}, {"title", "Library only"}, {"writeFile", false}}.dump());
  CHECK(res["items"][0]["fileWritten"] == false);
  CHECK(track(ctx.ptr, id)["title"] == "Library only");
  auto tags = yinxia::meta::readTags(file);
  REQUIRE(tags.has_value());
  CHECK_FALSE(tags->title.has_value()); // 裸 WAV，文件没被碰
}

TEST_CASE("updateTags on several ids changes album-level fields; per-track fields need one id",
          "[ffi][tags]") {
  TempDir dir;
  const auto music = dir.path / "music";
  fs::create_directories(music);
  yxtest::writeWav(music / "a.wav");
  yxtest::writeWav(music / "b.wav");
  Ctx ctx;
  EventSink sink;
  auto first = scanOne(ctx, dir, music, sink);
  auto tracks = data(ctx.ptr, "library.tracks.query", json{{"limit", 50}}.dump());
  REQUIRE(tracks["items"].size() == 2);
  auto ids = json::array();
  for (const auto& t : tracks["items"]) ids.push_back(t["id"]);
  CHECK(ids[0].get<std::string>() == first);

  auto res = data(ctx.ptr, "library.tracks.updateTags",
                  json{{"ids", ids}, {"album", "\xe5\x90\x88\xe9\x9b\x86"}, {"albumArtist", "Various Artists"}}.dump());
  CHECK(res["items"].size() == 2);
  for (const auto& t : tracks["items"]) {
    auto row = track(ctx.ptr, t["id"].get<std::string>());
    CHECK(row["album"] == "\xe5\x90\x88\xe9\x9b\x86");
    CHECK(row["albumArtist"] == "Various Artists");
    // 歌名没动（各是各的文件名）。
    CHECK(row["title"] == t["title"]);
  }

  CHECK(errorCode(ctx.ptr, "library.tracks.updateTags",
                  json{{"ids", ids}, {"title", "x"}}.dump()) == "invalid_arg");
  CHECK(errorCode(ctx.ptr, "library.tracks.updateTags",
                  json{{"ids", json::array({first})}}.dump()) == "invalid_arg");
  CHECK(errorCode(ctx.ptr, "library.tracks.updateTags",
                  json{{"ids", json::array({"nope"})}, {"title", "x"}}.dump()) == "not_found");
  CHECK(errorCode(ctx.ptr, "library.tracks.updateTags",
                  json{{"ids", json::array({first})}, {"trackNo", "seven"}}.dump()) == "invalid_arg");
}

#ifdef _WIN32
TEST_CASE("updateTags leaves the library untouched when the file cannot be replaced", "[ffi][tags]") {
  TempDir dir;
  const auto music = dir.path / "music";
  fs::create_directories(music);
  const auto file = music / "song.wav";
  yxtest::writeWav(file);
  Ctx ctx;
  EventSink sink;
  auto id = scanOne(ctx, dir, music, sink);
  // 只读文件：拷副本能成、写副本能成、替换回去被拒——整批回滚，库里还是旧的。
  fs::permissions(file, fs::perms::owner_write, fs::perm_options::remove);
  const auto code = errorCode(ctx.ptr, "library.tracks.updateTags",
                              json{{"ids", json::array({json(id)})}, {"title", "Nope"}}.dump());
  fs::permissions(file, fs::perms::owner_write, fs::perm_options::add);
  CHECK(code == "io_error");
  CHECK(track(ctx.ptr, id)["title"] == "song");
  // 临时副本清掉了。
  size_t files = 0;
  for (const auto& e : fs::directory_iterator(music)) {
    (void)e;
    ++files;
  }
  CHECK(files == 1);
}
#endif

#endif // YINXIA_NO_TAGLIB
