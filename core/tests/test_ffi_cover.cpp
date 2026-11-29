// design.md §4.2 `cover.get` 的端到端测试：真的扫一遍带封面的目录，
// 再按 px 把缓存里的文件路径取回来。
#include <catch2/catch_test_macros.hpp>

#include <chrono>
#include <filesystem>
#include <string>
#include <thread>

#include "audio_fixture.h"
#include "cover/cover_cache.h"
#include "cover/cover_extractor.h"
#include "ffi_test_util.h"
#include "image_fixture.h"
#include "util/sha1.h"

namespace fs = std::filesystem;
using nlohmann::json;
using yxtest::Ctx;
using yxtest::data;
using yxtest::errorCode;
using yxtest::openCtx;
using yxtest::TempDir;

namespace {

void waitForScanDone(yx_ctx* ctx, int timeoutMs = 10000) {
  using namespace std::chrono;
  auto deadline = steady_clock::now() + milliseconds(timeoutMs);
  while (steady_clock::now() < deadline) {
    if (!data(ctx, "library.scan.status")["running"].get<bool>()) return;
    std::this_thread::sleep_for(milliseconds(5));
  }
  FAIL("scan did not finish within the timeout");
}

// 扫一个只有一首歌 + 一张同目录封面的 root，返回那首歌的 track json。
json scanOneTrackWithCover(yx_ctx* ctx, const TempDir& dir, const std::string& png) {
  const auto music = dir.path / "music";
  yxtest::writeWav(music / "01 - Alpha.wav");
  yxtest::writeBytes(music / "cover.png", png);

  data(ctx, "library.addRoot", json{{"path", music.string()}}.dump());
  data(ctx, "library.scan.start");
  waitForScanDone(ctx);

  auto items = data(ctx, "library.tracks.query")["items"];
  REQUIRE(items.size() == 1);
  return items[0];
}

// 把一张图直接塞进缓存，返回它的 cover_id。用于不经扫描、直接造出
// "库里有 cover_id"状态的用例。
std::string seedCover(const TempDir& dir, const std::string& png) {
  yinxia::cover::CoverImage image;
  image.bytes = png;
  image.format = yinxia::cover::ImageFormat::Png;
  yinxia::cover::CoverCache cache(dir.path / "covers");
  auto stored = cache.put(image);
  REQUIRE(stored.has_value());
  return stored->coverId;
}

// 同一张专辑的两首歌，只有第一首带 cover_id。返回 {带封面的 id, 不带的 id}。
std::pair<std::string, std::string> seedAlbum(const TempDir& dir,
                                              const std::string& coverId,
                                              const std::string& album,
                                              const std::string& albumArtist) {
  using namespace yinxia::db;
  Database db = Database::open(dir.dbPath());
  migrate(db);
  db.prepare("INSERT INTO roots (id, path, enabled, added_at) VALUES ('r1','/m',1,0)").step();

  ScanTrackInput in;
  in.rootId = "r1";
  in.artist = albumArtist;
  in.album = album;
  in.albumArtist = albumArtist;
  in.durationMs = 1000;
  in.size = 10;
  in.mtime = 10;

  auto txn = db.begin();
  in.path = "01.mp3";
  in.title = "One";
  in.coverId = coverId;
  auto withCover = upsertFromScan(db, in, 1000, "seed");
  in.path = "02.mp3";
  in.title = "Two";
  in.coverId.reset();
  auto withoutCover = upsertFromScan(db, in, 1001, "seed");
  txn.commit();
  return {withCover, withoutCover};
}

} // namespace

TEST_CASE("cover.get returns the cached original and thumbnails", "[ffi][cover]") {
  TempDir dir;
  Ctx ctx;
  openCtx(ctx, dir);

  const auto png = yxtest::makePng(500, 500);
  auto track = scanOneTrackWithCover(ctx.ptr, dir, png);

  // 扫描把 cover_id 写进了库，而且就是原始字节的 sha1。
  REQUIRE_FALSE(track["coverId"].is_null());
  CHECK(track["coverId"].get<std::string>() == yinxia::util::sha1Hex(png));

  const auto id = track["id"].get<std::string>();
  auto get = [&](int px) {
    return data(ctx.ptr, "cover.get", json{{"trackId", id}, {"px", px}}.dump());
  };

  auto original = get(0)["path"].get<std::string>();
  CHECK(fs::exists(original));
  CHECK(fs::path(original).extension() == ".png");

  for (int px : {160, 320}) {
    INFO(px);
    auto thumb = get(px)["path"].get<std::string>();
    CHECK(fs::exists(thumb));
    CHECK(thumb != original);
    // 缩略图一律 JPEG（见 cover_cache.cpp 里关于格式的说明）。
    CHECK(fs::path(thumb).extension() == ".jpg");
  }
}

TEST_CASE("cover.get defaults to the original when px is omitted", "[ffi][cover]") {
  TempDir dir;
  Ctx ctx;
  openCtx(ctx, dir);

  auto track = scanOneTrackWithCover(ctx.ptr, dir, yxtest::makePng(120, 120));
  const auto id = track["id"].get<std::string>();

  auto withoutPx = data(ctx.ptr, "cover.get", json{{"trackId", id}}.dump());
  auto withZero = data(ctx.ptr, "cover.get", json{{"trackId", id}, {"px", 0}}.dump());
  CHECK(withoutPx["path"] == withZero["path"]);
  CHECK_FALSE(withoutPx["path"].is_null());
}

TEST_CASE("cover.get falls back to the original when a thumbnail is missing",
          "[ffi][cover]") {
  // 用户手动清了 covers/160/ 这一档（或者上次写缩略图时被杀进程）。
  TempDir dir;
  Ctx ctx;
  openCtx(ctx, dir);

  auto track = scanOneTrackWithCover(ctx.ptr, dir, yxtest::makePng(300, 300));
  const auto id = track["id"].get<std::string>();

  auto original = data(ctx.ptr, "cover.get", json{{"trackId", id}, {"px", 0}}.dump())["path"];
  fs::remove_all(dir.path / "covers" / "160");

  auto fallback = data(ctx.ptr, "cover.get", json{{"trackId", id}, {"px", 160}}.dump());
  CHECK(fallback["path"] == original);
}

TEST_CASE("cover.get yields null for a track without a cover", "[ffi][cover]") {
  // 库里大半曲目没有封面，这是常态而不是错误：返回 path=null，不抛 not_found。
  TempDir dir;
  auto ids = yxtest::seedTracks(dir, {"Alpha"});
  Ctx ctx;
  openCtx(ctx, dir);

  auto res = data(ctx.ptr, "cover.get", json{{"trackId", ids[0]}}.dump());
  CHECK(res["path"].is_null());
}

TEST_CASE("cover.get yields null when the cached file is gone", "[ffi][cover]") {
  // cover_id 还在库里，缓存目录却被清空了。下次扫描会补回来，这中间不该报错。
  TempDir dir;
  Ctx ctx;
  openCtx(ctx, dir);

  auto track = scanOneTrackWithCover(ctx.ptr, dir, yxtest::makePng(200, 200));
  const auto id = track["id"].get<std::string>();
  fs::remove_all(dir.path / "covers");

  auto res = data(ctx.ptr, "cover.get", json{{"trackId", id}}.dump());
  CHECK(res["path"].is_null());
}

TEST_CASE("cover.get validates its arguments", "[ffi][cover]") {
  TempDir dir;
  auto ids = yxtest::seedTracks(dir, {"Alpha"});
  Ctx ctx;
  openCtx(ctx, dir);

  CHECK(errorCode(ctx.ptr, "cover.get", "{}") == "invalid_arg");
  CHECK(errorCode(ctx.ptr, "cover.get", R"({"trackId":""})") == "invalid_arg");
  CHECK(errorCode(ctx.ptr, "cover.get", R"({"trackId":"t1","px":"160"})") == "invalid_arg");
  // 缓存里只有 0/160/320 三档，别的尺寸不悄悄挑最近的一档。
  CHECK(errorCode(ctx.ptr, "cover.get",
                  json{{"trackId", ids[0]}, {"px", 200}}.dump()) == "invalid_arg");
  CHECK(errorCode(ctx.ptr, "cover.get", R"({"trackId":"nope"})") == "not_found");
  // coverId 与 trackId 二选一；两个都给是调用方自己没想清楚。
  CHECK(errorCode(ctx.ptr, "cover.get",
                  json{{"trackId", ids[0]}, {"coverId", "abc"}}.dump()) == "invalid_arg");
  CHECK(errorCode(ctx.ptr, "cover.get", R"({"coverId":""})") == "invalid_arg");
}

// —— §6.2 第三级：自己没有封面时借同专辑其他曲目的 ————————————

TEST_CASE("cover.get borrows a cover from the same album", "[ffi][cover]") {
  TempDir dir;
  const auto coverId = seedCover(dir, yxtest::makePng(128, 128));
  auto [withCover, withoutCover] = seedAlbum(dir, coverId, "Album", "Artist");

  Ctx ctx;
  openCtx(ctx, dir);

  auto owner = data(ctx.ptr, "cover.get", json{{"trackId", withCover}}.dump());
  auto borrower = data(ctx.ptr, "cover.get", json{{"trackId", withoutCover}}.dump());
  REQUIRE_FALSE(owner["path"].is_null());
  CHECK(borrower["path"] == owner["path"]);

  // 借来的那张同样有缩略图可取——走的是同一个 cover_id。
  auto thumb = data(ctx.ptr, "cover.get",
                    json{{"trackId", withoutCover}, {"px", 160}}.dump());
  CHECK(fs::exists(thumb["path"].get<std::string>()));
}

TEST_CASE("cover.get does not borrow across the untagged pile", "[ffi][cover]") {
  // album 和 albumArtist 都为空的曲目不构成一张专辑：随便借一张封面会让库里
  // 所有没标签的歌共用同一张图。
  TempDir dir;
  const auto coverId = seedCover(dir, yxtest::makePng(96, 96));
  auto [withCover, withoutCover] = seedAlbum(dir, coverId, "", "");

  Ctx ctx;
  openCtx(ctx, dir);

  CHECK_FALSE(data(ctx.ptr, "cover.get", json{{"trackId", withCover}}.dump())["path"]
                  .is_null());
  CHECK(data(ctx.ptr, "cover.get", json{{"trackId", withoutCover}}.dump())["path"]
            .is_null());
}

// —— coverId 直取：专辑网格的取图路径 ——————————————————————————

TEST_CASE("cover.get resolves a cover by its id", "[ffi][cover]") {
  // `library.albums.query` 的 coverId 是组内 MAX(cover_id)，UI 拿它直接取
  // 图。语义：文件在就给路径，不在就 null——聚合已经借完封面了，这里
  // 不再做第三级兜底，也不把未知 id 当 not_found。
  TempDir dir;
  const auto png = yxtest::makePng(128, 128);
  const auto coverId = seedCover(dir, png);
  auto [withCover, withoutCover] = seedAlbum(dir, coverId, "Album", "Artist");

  Ctx ctx;
  openCtx(ctx, dir);

  auto albums = data(ctx.ptr, "library.albums.query")["items"];
  REQUIRE(albums.size() == 1);
  REQUIRE(albums[0]["coverId"].get<std::string>() == coverId);

  // 聚合给的 id 与 trackId 取到的是同一张图（同一个 cover_id）。
  auto byTrack = data(ctx.ptr, "cover.get", json{{"trackId", withCover}}.dump());
  auto byId = data(ctx.ptr, "cover.get", json{{"coverId", coverId}}.dump());
  CHECK(byId["path"] == byTrack["path"]);
  CHECK(fs::exists(byId["path"].get<std::string>()));

  // px 对 coverId 直取同样有效。
  auto thumb = data(ctx.ptr, "cover.get", json{{"coverId", coverId}, {"px", 160}}.dump());
  CHECK(fs::exists(thumb["path"].get<std::string>()));

  // 缓存里没有的 id 不是错误：UI 显示占位图。这就是专辑网格对
  // "聚合过、文件没了"的全部期望。
  auto missing = data(ctx.ptr, "cover.get", json{{"coverId", "deadbeef"}}.dump());
  CHECK(missing["path"].is_null());
}

#ifndef YINXIA_NO_TAGLIB

TEST_CASE("cover.get serves the embedded cover when there is one", "[ffi][cover]") {
  TempDir dir;
  Ctx ctx;
  openCtx(ctx, dir);

  const auto music = dir.path / "music";
  const auto audio = music / "01 - Alpha.wav";
  const auto sidecar = yxtest::makePng(64, 64);
  const auto embedded = yxtest::makePng(256, 256);
  yxtest::writeWav(audio);
  REQUIRE(yxtest::embedPicture(audio, embedded));
  yxtest::writeBytes(music / "cover.png", sidecar);

  data(ctx.ptr, "library.addRoot", json{{"path", music.string()}}.dump());
  data(ctx.ptr, "library.scan.start");
  waitForScanDone(ctx.ptr);

  auto items = data(ctx.ptr, "library.tracks.query")["items"];
  REQUIRE(items.size() == 1);
  CHECK(items[0]["coverId"].get<std::string>() == yinxia::util::sha1Hex(embedded));

  auto res = data(ctx.ptr, "cover.get",
                  json{{"trackId", items[0]["id"]}, {"px", 160}}.dump());
  CHECK(fs::exists(res["path"].get<std::string>()));
}

#endif // YINXIA_NO_TAGLIB
