// design.md §4.2 library.scan.* 的端到端测试：真的建文件、真的扫进 sqlite、
// 真的收 §4.3 的 scan.progress / scan.done 事件。
#include <catch2/catch_test_macros.hpp>

#include <chrono>
#include <filesystem>
#include <fstream>
#include <string>
#include <thread>

#include "audio_fixture.h"
#include "ffi_test_util.h"

namespace fs = std::filesystem;
using nlohmann::json;
using yxtest::Ctx;
using yxtest::data;
using yxtest::errorCode;
using yxtest::EventSink;
using yxtest::openCtx;
using yxtest::TempDir;

namespace {

void writeAudio(const fs::path& p, size_t bytes = 2048) {
  fs::create_directories(p.parent_path());
  std::ofstream out(p, std::ios::binary);
  out << std::string(bytes, 'x');
}

// 扫描是异步的，所以所有用例都得等它收尾。超时就让用例失败，不要无限等。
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

std::string addRootAndScan(yx_ctx* ctx, const fs::path& musicDir) {
  auto rootId = data(ctx, "library.addRoot",
                     json{{"path", musicDir.string()}}.dump())["rootId"]
                    .get<std::string>();
  auto scanId = data(ctx, "library.scan.start")["scanId"].get<std::string>();
  CHECK_FALSE(scanId.empty());
  return rootId;
}

} // namespace

TEST_CASE("library.scan.status is idle before any scan", "[ffi][scan]") {
  TempDir dir;
  Ctx ctx;
  openCtx(ctx, dir);

  auto status = data(ctx.ptr, "library.scan.status");
  CHECK(status["running"] == false);
  CHECK(status["state"] == "idle");
  CHECK(status["total"] == 0);
  CHECK(status["scanned"] == 0);
  CHECK(status["currentFile"] == "");
}

TEST_CASE("remote scan only parses changes and removes old tracks after a complete walk", "[ffi][remote]") {
  TempDir dir;
  Ctx ctx;
  openCtx(ctx, dir);
  const auto call = [&](const char* method, const json& args) {
    return data(ctx.ptr, method, args.dump());
  };
  const auto account = call("account.upsert", {{"kind", "webdav"},
    {"identity", "https://nas.test/dav/|listener"}, {"displayName", "NAS"},
    {"config", {{"baseUrl", "https://nas.test/dav/"}, {"password", "exclude-me"}}}})["id"];
  const auto rootArgs = json{{"kind", "webdav"}, {"accountId", account},
    {"path", "webdav+https://nas.test/dav/music"}, {"locator", "music"}};
  const auto root = call("library.addRoot", rootArgs)["rootId"];
  CHECK(data(ctx.ptr, "account.list").dump().find("exclude-me") == std::string::npos);
  auto session = call("library.scan.remote.begin", {{"rootId", root}})["sessionId"];
  const auto fixture = dir.path / "fixture.wav";
  yxtest::writeWav(fixture);
  const std::string path = "\xE9\x9F\xB3\xE4\xB9\x90.wav";
  const json entry{{"path", path}, {"size", fs::file_size(fixture)},
    {"mtime", 123000}, {"locator", "provider-id"}};
  CHECK(call("library.scan.remote.diff", {{"sessionId", session},
    {"entries", json::array({entry})}})["changed"].size() == 1);
  auto probe = dir.path / "cache" / "probe" / session.get<std::string>();
  fs::create_directories(probe);
  probe /= "track.bin";
  fs::copy_file(fixture, probe);
  auto parse = entry;
  parse.update(json{{"sessionId", session}, {"round", 1},
    {"chunks", json::array({{{"offset", 0}, {"file", probe.string()}}})}});
  CHECK(call("library.scan.remote.parse", parse)["status"] != "need");
  CHECK(call("library.scan.remote.finish", {{"sessionId", session}, {"complete", true}})["added"] == 1);
  auto tracks = data(ctx.ptr, "library.tracks.query");
  REQUIRE(tracks["total"] == 1);
  CHECK(tracks["items"][0]["path"] == path);
  CHECK(tracks["items"][0]["locator"] == "provider-id");

  session = call("library.scan.remote.begin", {{"rootId", root}})["sessionId"];
  CHECK(call("library.scan.remote.diff", {{"sessionId", session},
    {"entries", json::array({entry})}})["changed"].empty());
  call("library.scan.cancel", {{"scanId", session}});
  CHECK(call("library.scan.remote.finish", {{"sessionId", session}, {"complete", true}})["removed"] == 0);
  CHECK(data(ctx.ptr, "library.tracks.query")["total"] == 1);
  session = call("library.scan.remote.begin", {{"rootId", root}})["sessionId"];
  CHECK(call("library.scan.remote.finish", {{"sessionId", session}, {"complete", false}})["removed"] == 0);
  CHECK(data(ctx.ptr, "library.tracks.query")["total"] == 1);
  session = call("library.scan.remote.begin", {{"rootId", root}})["sessionId"];
  CHECK(call("library.scan.remote.finish", {{"sessionId", session}, {"complete", true}})["removed"] == 1);
  CHECK(data(ctx.ptr, "library.tracks.query")["total"] == 0);

  call("account.remove", {{"id", account}});
  CHECK(data(ctx.ptr, "library.roots")["items"][0]["state"] == "needs_auth");
  const auto other = call("account.upsert", {{"kind", "webdav"},
    {"identity", "https://nas.test/dav/|listener"}, {"displayName", "NAS"},
    {"config", {{"baseUrl", "https://nas.test/dav/"}}}})["id"];
  auto reattach = rootArgs;
  reattach["accountId"] = other;
  CHECK(call("library.addRoot", reattach)["rootId"] == root);
  CHECK(data(ctx.ptr, "library.roots")["items"][0]["state"] == "ready");
}

TEST_CASE("library.scan.start imports audio files into the library", "[ffi][scan]") {
  TempDir dir;
  auto music = dir.path / "music";
  writeAudio(music / "01 - Alpha.mp3");
  writeAudio(music / "Artist" / "Album" / "02 - Bravo.flac");
  writeAudio(music / "cover.jpg");
  writeAudio(music / "tiny.mp3", 100);
  writeAudio(music / "locked.ncm");

  Ctx ctx;
  EventSink sink;
  openCtx(ctx, dir, sink);
  addRootAndScan(ctx.ptr, music);
  auto status = waitForScanDone(ctx.ptr);

  CHECK(status["state"] == "done");
  CHECK(status["total"] == 2);
  CHECK(status["added"] == 2);
  CHECK(status["updated"] == 0);
  CHECK(status["removed"] == 0);
  CHECK(status["skippedEncrypted"] == 1);
  // 这两个文件是一堆 'x'，TagLib 认得出扩展名但读不到任何标签，
  // 所以标题走文件名兜底、两首都计入 needs_meta。
  CHECK(status["needsMeta"] == 2);

  auto page = data(ctx.ptr, "library.tracks.query");
  REQUIRE(page["total"] == 2);
  std::vector<std::string> titles;
  for (const auto& t : page["items"]) titles.push_back(t["title"].get<std::string>());
  std::sort(titles.begin(), titles.end());
  CHECK(titles == std::vector<std::string>{"Alpha", "Bravo"});
}

TEST_CASE("library.scan emits progress and a single done event", "[ffi][scan]") {
  TempDir dir;
  auto music = dir.path / "music";
  for (int i = 0; i < 5; ++i) {
    writeAudio(music / (std::to_string(i) + ".mp3"));
  }

  Ctx ctx;
  EventSink sink;
  openCtx(ctx, dir, sink);
  addRootAndScan(ctx.ptr, music);
  waitForScanDone(ctx.ptr);

  auto done = sink.ofType("scan.done");
  REQUIRE(done.size() == 1);
  CHECK(done[0]["state"] == "done");
  CHECK(done[0]["added"] == 5);
  CHECK(done[0].contains("scanId"));
  CHECK(done[0]["elapsedMs"].get<int64_t>() >= 0);

  // 入库有变化时跟一条 library.changed，UI 据此刷新列表。
  CHECK(sink.ofType("library.changed").size() == 1);
  // scan.progress 受 250ms 节流，小库里可能只有一条，但不能一条都没有。
  CHECK(sink.ofType("scan.progress").size() >= 1);
}

TEST_CASE("rescanning an unchanged library adds nothing", "[ffi][scan]") {
  TempDir dir;
  auto music = dir.path / "music";
  writeAudio(music / "a.mp3");
  writeAudio(music / "b.mp3");

  Ctx ctx;
  openCtx(ctx, dir);
  addRootAndScan(ctx.ptr, music);
  waitForScanDone(ctx.ptr);

  data(ctx.ptr, "library.scan.start");
  auto second = waitForScanDone(ctx.ptr);

  CHECK(second["added"] == 0);
  CHECK(second["updated"] == 0);
  CHECK(second["removed"] == 0);
  // 两首都走了"size/mtime 没变"的快路径。
  CHECK(second["skipped"] == 2);
  CHECK(data(ctx.ptr, "library.tracks.query")["total"] == 2);
}

TEST_CASE("rescanning picks up new and deleted files", "[ffi][scan]") {
  TempDir dir;
  auto music = dir.path / "music";
  writeAudio(music / "a.mp3");
  writeAudio(music / "b.mp3");

  Ctx ctx;
  openCtx(ctx, dir);
  addRootAndScan(ctx.ptr, music);
  waitForScanDone(ctx.ptr);

  fs::remove(music / "b.mp3");
  writeAudio(music / "c.mp3");

  data(ctx.ptr, "library.scan.start");
  auto second = waitForScanDone(ctx.ptr);

  CHECK(second["added"] == 1);
  CHECK(second["removed"] == 1);
  // 墓碑行不出现在列表里。
  auto page = data(ctx.ptr, "library.tracks.query");
  REQUIRE(page["total"] == 2);
}

TEST_CASE("a deleted file coming back revives its row", "[ffi][scan]") {
  TempDir dir;
  auto music = dir.path / "music";
  writeAudio(music / "a.mp3");

  Ctx ctx;
  openCtx(ctx, dir);
  addRootAndScan(ctx.ptr, music);
  waitForScanDone(ctx.ptr);
  auto originalId =
      data(ctx.ptr, "library.tracks.query")["items"][0]["id"].get<std::string>();

  fs::remove(music / "a.mp3");
  data(ctx.ptr, "library.scan.start");
  waitForScanDone(ctx.ptr);
  CHECK(data(ctx.ptr, "library.tracks.query")["total"] == 0);

  writeAudio(music / "a.mp3");
  data(ctx.ptr, "library.scan.start");
  auto third = waitForScanDone(ctx.ptr);

  // 复活走的是 updated 而不是 added——行还是原来那一行，歌单引用不能断。
  CHECK(third["updated"] == 1);
  CHECK(third["added"] == 0);
  auto page = data(ctx.ptr, "library.tracks.query");
  REQUIRE(page["total"] == 1);
  CHECK(page["items"][0]["id"].get<std::string>() == originalId);
}

TEST_CASE("library.scan.start rejects a second concurrent scan", "[ffi][scan]") {
  TempDir dir;
  auto music = dir.path / "music";
  // 文件多一点，保证第二次 start 发出去时第一次还在跑。
  for (int i = 0; i < 300; ++i) {
    writeAudio(music / (std::to_string(i) + ".mp3"));
  }

  Ctx ctx;
  openCtx(ctx, dir);
  addRootAndScan(ctx.ptr, music);

  auto second = yxtest::call(ctx.ptr, "library.scan.start", "{}");
  if (second["ok"] == false) {
    CHECK(second["error"]["code"] == "busy");
  } else {
    // 极快的机器上第一次可能已经结束了——那也只能说明它没并发跑，不算失败。
    WARN("first scan finished before the second start");
  }
  waitForScanDone(ctx.ptr, 30000);
}

TEST_CASE("library.scan.cancel stops a running scan", "[ffi][scan]") {
  TempDir dir;
  auto music = dir.path / "music";
  for (int i = 0; i < 400; ++i) {
    writeAudio(music / (std::to_string(i) + ".mp3"));
  }

  Ctx ctx;
  EventSink sink;
  openCtx(ctx, dir, sink);
  addRootAndScan(ctx.ptr, music);
  data(ctx.ptr, "library.scan.cancel");

  auto status = waitForScanDone(ctx.ptr, 30000);
  CHECK((status["state"] == "cancelled" || status["state"] == "done"));
  // 不管是取消还是刚好跑完，scan.done 都必须发且只发一条（§4.3）。
  CHECK(sink.ofType("scan.done").size() == 1);
}

TEST_CASE("library.scan.cancel without a running scan returns ok false", "[ffi][scan]") {
  TempDir dir;
  Ctx ctx;
  openCtx(ctx, dir);
  CHECK(data(ctx.ptr, "library.scan.cancel")["ok"] == false);
  CHECK(data(ctx.ptr, "library.scan.cancel", json{{"scanId", "nope"}}.dump())["ok"] == false);
}

TEST_CASE("library.scan.start reports not_found for an unknown root", "[ffi][scan]") {
  TempDir dir;
  Ctx ctx;
  openCtx(ctx, dir);
  CHECK(errorCode(ctx.ptr, "library.scan.start", json{{"rootIds", {"nope"}}}.dump()) ==
        "not_found");
}

TEST_CASE("library.scan.start validates rootIds", "[ffi][scan]") {
  TempDir dir;
  Ctx ctx;
  openCtx(ctx, dir);
  CHECK(errorCode(ctx.ptr, "library.scan.start", json{{"rootIds", "x"}}.dump()) ==
        "invalid_arg");
  CHECK(errorCode(ctx.ptr, "library.scan.start", json{{"rootIds", json::array()}}.dump()) ==
        "invalid_arg");
}

TEST_CASE("scanning a root whose directory vanished fails that root", "[ffi][scan]") {
  TempDir dir;
  auto music = dir.path / "music";
  writeAudio(music / "a.mp3");

  Ctx ctx;
  openCtx(ctx, dir);
  auto rootId = data(ctx.ptr, "library.addRoot", json{{"path", music.string()}}.dump())
                    ["rootId"].get<std::string>();
  fs::remove_all(music);

  data(ctx.ptr, "library.scan.start", json{{"rootIds", {rootId}}}.dump());
  auto status = waitForScanDone(ctx.ptr);

  CHECK(status["state"] == "failed");
  CHECK(status["error"].get<std::string>().find("io_error") != std::string::npos);
}

#ifndef YINXIA_NO_TAGLIB
TEST_CASE("scanning real tagged files fills the library from their tags", "[ffi][scan]") {
  TempDir dir;
  auto music = dir.path / "music";
  yxtest::TagFields fields;
  fields.title = "Spiegel im Spiegel";
  fields.artist = "Arvo Part";
  fields.album = "Alina";
  fields.albumArtist = "Arvo Part";
  fields.genre = "Classical";
  fields.trackNumber = "2/5";
  fields.date = "1999";
  REQUIRE(yxtest::writeTaggedWav(music / "01 - whatever.wav", fields, 1200));
  // 第二个文件故意不写标签：同一次扫描里混着有标签和没标签的，needs_meta 才有意义。
  yxtest::writeWav(music / "bare.wav");

  Ctx ctx;
  openCtx(ctx, dir);
  addRootAndScan(ctx.ptr, music);
  auto status = waitForScanDone(ctx.ptr);

  CHECK(status["state"] == "done");
  CHECK(status["added"] == 2);
  CHECK(status["needsMeta"] == 1);

  auto page = data(ctx.ptr, "library.tracks.query",
                   json{{"filter", {{"search", "Spiegel"}}}}.dump());
  REQUIRE(page["total"] == 1);
  const auto& t = page["items"][0];
  CHECK(t["title"] == "Spiegel im Spiegel");
  CHECK(t["artist"] == "Arvo Part");
  CHECK(t["album"] == "Alina");
  CHECK(t["albumArtist"] == "Arvo Part");
  CHECK(t["genre"] == "Classical");
  CHECK(t["trackNo"] == 2); // "2/5" 只取前半截
  CHECK(t["year"] == 1999);
  CHECK(t["format"] == "wav");
  CHECK(t["durationMs"].get<int64_t>() >= 1100);
  CHECK(t["sampleRate"] == 8000);
  CHECK(t["channels"] == 1);

  // 没标签的那个仍然入库，只是标题退回文件名。
  auto bare = data(ctx.ptr, "library.tracks.query",
                   json{{"filter", {{"search", "bare"}}}}.dump());
  REQUIRE(bare["total"] == 1);
  CHECK(bare["items"][0]["title"] == "bare");
}

TEST_CASE("scanning keeps non-ASCII tags intact end to end", "[ffi][scan]") {
  TempDir dir;
  auto music = dir.path / "music";
  yxtest::TagFields fields;
  fields.title = "\xe6\x9c\x88\xe4\xba\xae\xe4\xbb\xa3\xe8\xa1\xa8\xe6\x88\x91\xe7\x9a\x84\xe5\xbf\x83";
  fields.artist = "\xe9\x82\x93\xe4\xb8\xbd\xe5\x90\x9b";
  REQUIRE(yxtest::writeTaggedWav(music / "track.wav", fields));

  Ctx ctx;
  openCtx(ctx, dir);
  addRootAndScan(ctx.ptr, music);
  waitForScanDone(ctx.ptr);

  // TagLib -> UTF-8 -> sqlite -> JSON，中间任何一段换了编码这里就对不上。
  auto page = data(ctx.ptr, "library.tracks.query");
  REQUIRE(page["total"] == 1);
  CHECK(page["items"][0]["title"] == *fields.title);
  CHECK(page["items"][0]["artist"] == *fields.artist);
}

TEST_CASE("retagging a file updates the row on the next scan", "[ffi][scan]") {
  TempDir dir;
  auto music = dir.path / "music";
  auto file = music / "song.wav";
  yxtest::TagFields before;
  before.title = "Working Title";
  before.artist = "Unknown";
  REQUIRE(yxtest::writeTaggedWav(file, before));

  Ctx ctx;
  openCtx(ctx, dir);
  addRootAndScan(ctx.ptr, music);
  waitForScanDone(ctx.ptr);
  auto originalId =
      data(ctx.ptr, "library.tracks.query")["items"][0]["id"].get<std::string>();

  yxtest::TagFields after;
  after.title = "Final Title";
  after.artist = "The Band";
  REQUIRE(yxtest::tagFile(file, after));
  // walker 的 mtime 只到秒（FAT/exFAT 的粒度本来就是 2 秒），而 ID3v2 标签区有
  // padding，改几个字符文件大小常常一个字节都不变。于是"同一秒内改标签"对
  // size+mtime 的 diff 来说是隐形的——真实世界里标签编辑器不会这么快，但测试会，
  // 所以这里显式把 mtime 推后，测的是"检测到变化之后做对了什么"。
  fs::last_write_time(file, fs::last_write_time(file) + std::chrono::seconds(2));

  data(ctx.ptr, "library.scan.start");
  auto second = waitForScanDone(ctx.ptr);

  // 改标签会改文件大小/mtime，于是 diff 判成 kModified 走 updated；
  // id 不变，歌单和收藏里的引用才不会断。
  CHECK(second["updated"] == 1);
  CHECK(second["added"] == 0);
  auto page = data(ctx.ptr, "library.tracks.query");
  REQUIRE(page["total"] == 1);
  CHECK(page["items"][0]["id"].get<std::string>() == originalId);
  CHECK(page["items"][0]["title"] == "Final Title");
  CHECK(page["items"][0]["artist"] == "The Band");
}
#endif // YINXIA_NO_TAGLIB

TEST_CASE("shutting down during a scan does not hang", "[ffi][scan]") {  TempDir dir;
  auto music = dir.path / "music";
  for (int i = 0; i < 300; ++i) {
    writeAudio(music / (std::to_string(i) + ".mp3"));
  }

  Ctx ctx;
  openCtx(ctx, dir);
  addRootAndScan(ctx.ptr, music);
  // Ctx 的析构会调 yx_shutdown，它必须先取消扫描再 join，否则这里会卡死。
  // 用例能跑完本身就是断言。
  SUCCEED();
}
