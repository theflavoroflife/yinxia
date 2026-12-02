// 覆盖 core/src/ffi/handlers_sync.h（design.md §6.7 的 sync.* 方法）：
//   1) sync.status 报 deviceId / 游标 / 挂起数；
//   2) sync.changes 从 push 游标起出本机流水（含快照），markPushed 后不再出；
//   3) sync.apply 把别的设备的歌单落库，cursor 同事务落地，坏变更只记 failed；
//   4) 参数校验走 invalid_arg。
//
// 注意：TEST_CASE 名字一律 ASCII（design.md §16.7 第 4 条踩坑记录）。
#include "ffi_test_util.h"

#include <string>

using namespace yxtest;

TEST_CASE("sync.status reports device, cursors and pending count", "[ffi][sync]") {
  TempDir dir;
  Ctx ctx;
  openCtx(ctx, dir);

  auto s = data(ctx.ptr, "sync.status");
  CHECK(s["deviceId"].is_string());
  CHECK_FALSE(s["deviceId"].get<std::string>().empty());
  CHECK(s["latestSeq"] == 0);
  CHECK(s["pushCursor"] == 0);
  CHECK(s["pullCursor"] == 0);
  CHECK(s["pending"] == 0);
}

TEST_CASE("sync.changes serves the local log after the push cursor with snapshots", "[ffi][sync]") {
  TempDir dir;
  auto ids = seedTracks(dir, {"A"});
  Ctx ctx;
  openCtx(ctx, dir);
  auto id = ids[0];
  data(ctx.ptr, "favorite.set", json{{"trackId", id}, {"value", true}}.dump());

  auto changes = data(ctx.ptr, "sync.changes");
  REQUIRE(changes["changes"].size() == 1);
  auto c = changes["changes"][0];
  CHECK(c["entity"] == "favorites");
  CHECK(c["entityId"] == id);
  CHECK(c["op"] == "upsert");
  CHECK(c["payload"]["track"]["title"] == "A");
  CHECK(c["payload"]["trackRef"] == "fp:Artist|Album|A|1");
  CHECK(c["seq"] == 2); // seq 1 是 seed 的 tracks 行
  CHECK(changes["nextSeq"] == 2);
  CHECK(changes["latestSeq"] == 2);

  // 推完标记游标，再问就没了。
  data(ctx.ptr, "sync.markPushed", json{{"seq", changes["nextSeq"]}}.dump());
  CHECK(data(ctx.ptr, "sync.changes")["changes"].empty());
  CHECK(data(ctx.ptr, "sync.status")["pushCursor"] == 2);
  // 指定 afterSeq 仍能看历史。
  CHECK(data(ctx.ptr, "sync.changes", json{{"afterSeq", 0}}.dump())["changes"].size() == 1);

  CHECK(errorCode(ctx.ptr, "sync.changes", json{{"limit", 0}}.dump()) == "invalid_arg");
  CHECK(errorCode(ctx.ptr, "sync.changes", json{{"afterSeq", -1}}.dump()) == "invalid_arg");
  CHECK(errorCode(ctx.ptr, "sync.markPushed", "{}") == "invalid_arg");
}

TEST_CASE("sync.apply lands a foreign playlist, stores the cursor and isolates bad changes", "[ffi][sync]") {
  TempDir dir;
  Ctx ctx;
  openCtx(ctx, dir);

  json good = {
      {"entity", "playlists"}, {"entityId", "p-1"}, {"op", "upsert"}, {"rev", 0},
      {"updatedAt", 1000}, {"deviceId", "dev-other"},
      {"payload", {{"id", "p-1"}, {"name", "From phone"}, {"sortKey", "A0"}, {"createdAt", 1000}}}};
  json bad = {{"entity", "playlist_items"}, {"entityId", "i-1"}, {"op", "upsert"}, {"rev", 0},
              {"updatedAt", 1000}, {"deviceId", "dev-other"},
              {"payload", {{"playlistId", "ghost"}, {"sortKey", "A0"}}}};
  auto atomic = data(ctx.ptr, "sync.apply",
                     json{{"changes", json::array({good, bad})}, {"cursor", 42},
                          {"requireComplete", true}}.dump());
  CHECK(atomic["failed"] == 1);
  CHECK(atomic["cursor"] == 0);
  CHECK(data(ctx.ptr, "playlist.list")["items"].empty());

  auto rep = data(ctx.ptr, "sync.apply",
                  json{{"changes", json::array({good, bad})}, {"cursor", 42}}.dump());
  CHECK(rep["applied"] == 1);
  CHECK(rep["failed"] == 1);
  CHECK(rep["cursor"] == 42);
  REQUIRE(rep["results"].size() == 2);
  CHECK(rep["results"][0]["status"] == "applied");
  CHECK(rep["results"][1]["status"] == "failed");
  CHECK(rep["results"][1]["error"] == "playlist not found: ghost");

  auto lists = data(ctx.ptr, "playlist.list");
  REQUIRE(lists["items"].size() == 1);
  CHECK(lists["items"][0]["name"] == "From phone");
  CHECK(data(ctx.ptr, "sync.status")["pullCursor"] == 42);

  // 同一条再来：duplicate。客户端模式不写本机 change_log。
  auto again = data(ctx.ptr, "sync.apply", json{{"changes", json::array({good})}}.dump());
  CHECK(again["duplicate"] == 1);
  CHECK(data(ctx.ptr, "sync.status")["latestSeq"] == 0);

  CHECK(errorCode(ctx.ptr, "sync.apply", json{{"changes", "nope"}}.dump()) == "invalid_arg");
  CHECK(errorCode(ctx.ptr, "sync.apply",
                  json{{"changes", json::array({json{{"entity", "x"}}})}}.dump()) == "invalid_arg");

  // 重新同步：游标归零。
  data(ctx.ptr, "sync.reset");
  auto s = data(ctx.ptr, "sync.status");
  CHECK(s["pullCursor"] == 0);
  CHECK(s["pushCursor"] == 0);
  auto retried = data(ctx.ptr, "sync.retryPending");
  CHECK(retried["pending"] == 0);
}

TEST_CASE("sync: history.record and playstate.set leave sync log rows", "[ffi][sync]") {
  TempDir dir;
  auto ids = seedTracks(dir, {"A"});
  Ctx ctx;
  openCtx(ctx, dir);
  auto id = ids[0];

  auto recorded = data(ctx.ptr, "history.record",
                       json{{"trackId", id}, {"playedAt", 5000}, {"positionMs", 300}}.dump());
  auto rowId = recorded["id"].get<int64_t>();
  auto changes = data(ctx.ptr, "sync.changes", json{{"entities", json::array({"history"})}}.dump());
  REQUIRE(changes["changes"].size() == 1);
  auto h = changes["changes"][0];
  CHECK(h["entityId"] == "h-" + std::to_string(rowId));
  CHECK(h["updatedAt"] == 5000);
  CHECK(h["payload"]["track"]["title"] == "A");
  CHECK(h["payload"]["positionMs"] == 300);

  // 进度：第一次记一条，30s 内的第二次不记（节流）。
  data(ctx.ptr, "playstate.set", json{{"trackId", id}, {"positionMs", 1000}}.dump());
  data(ctx.ptr, "playstate.set", json{{"trackId", id}, {"positionMs", 2000}}.dump());
  auto ps = data(ctx.ptr, "sync.changes", json{{"entities", json::array({"playstate"})}}.dump());
  REQUIRE(ps["changes"].size() == 1);
  CHECK(ps["changes"][0]["payload"]["positionMs"] == 1000);
  CHECK(ps["changes"][0]["payload"]["track"]["title"] == "A");
  CHECK(ps["changes"][0]["entityId"] == "fp:Artist|Album|A|1");

  // 两类都在默认的拉取范围里。
  auto all = data(ctx.ptr, "sync.changes");
  int seen = 0;
  for (const auto& c : all["changes"]) {
    if (c["entity"] == "history" || c["entity"] == "playstate") ++seen;
  }
  CHECK(seen == 2);
}
