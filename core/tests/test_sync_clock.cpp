// 覆盖 core/src/sync/clock.h（design.md §19.10.9 的逻辑时钟）：
//   1) nowMs 单调：连续两次至少差 1ms，且不早于系统时间；floor 写在 meta 里；
//   2) observe：过去的对端时间戳不动 floor；未来的（24h 以内）把 floor 抬到它；
//      超过 24h 的被夹到「系统时间 + 24h」；非正数忽略；
//   3) meta 里的 floor 是坏文本时当 0；
//   4) applyChanges 对每条对端变更调 observe：之后本机的写入排在它后面。
//
// 注意：TEST_CASE 名字一律 ASCII（design.md §16.7 第 4 条踩坑记录）。
#include "db/migrations.h"
#include "db/repo_meta.h"
#include "db/repo_favorites.h"
#include "db/repo_tracks.h"
#include "db/track_identity.h"
#include "sync/apply.h"
#include "sync/clock.h"

#include <string>

#include <chrono>

#include <catch2/catch_test_macros.hpp>

using yinxia::Json;
using namespace yinxia::db;
using namespace yinxia::sync;

namespace {

int64_t systemMs() {
  return std::chrono::duration_cast<std::chrono::milliseconds>(
             std::chrono::system_clock::now().time_since_epoch())
      .count();
}

int64_t floorOf(Database& db) {
  auto v = getMeta(db, kMetaClockFloor);
  return v ? std::stoll(*v) : 0;
}

constexpr int64_t kHour = 60 * 60 * 1000;

} // namespace

TEST_CASE("sync clock: nowMs is monotonic and never behind the system clock", "[sync][clock]") {
  Database db = Database::open(":memory:");
  migrate(db);

  const int64_t before = systemMs();
  const int64_t a = nowMs(db);
  const int64_t b = nowMs(db);
  CHECK(a >= before);
  CHECK(b >= a + 1);
  CHECK(floorOf(db) == b);

  // 就算系统时间被往回拨（这里直接把 floor 抬到未来模拟），下一次仍然只往前走。
  setMeta(db, kMetaClockFloor, std::to_string(b + kHour));
  CHECK(nowMs(db) == b + kHour + 1);
  CHECK(nowMs(db) == b + kHour + 2);
}

TEST_CASE("sync clock: observe raises the floor only for plausible remote timestamps",
          "[sync][clock]") {
  Database db = Database::open(":memory:");
  migrate(db);
  setMeta(db, kMetaClockFloor, "1000");

  SECTION("past timestamps are ignored") {
    observe(db, 999);
    CHECK(floorOf(db) == 1000);
    observe(db, 0);
    observe(db, -5);
    CHECK(floorOf(db) == 1000);
  }

  SECTION("a remote clock ahead by an hour moves the floor to it") {
    const int64_t remote = systemMs() + kHour;
    observe(db, remote);
    CHECK(floorOf(db) == remote);
    CHECK(nowMs(db) == remote + 1);
  }

  SECTION("a remote clock years ahead is capped at now + 24h") {
    const int64_t before = systemMs();
    observe(db, before + 10 * 365 * 24 * kHour);
    const int64_t floor = floorOf(db);
    CHECK(floor >= before + 24 * kHour);
    CHECK(floor <= systemMs() + 24 * kHour);
  }

  SECTION("a lower remote timestamp never lowers the floor") {
    observe(db, 5000);
    observe(db, 2000);
    CHECK(floorOf(db) == 5000);
  }
}

TEST_CASE("sync clock: a corrupt floor in meta is treated as zero", "[sync][clock]") {
  Database db = Database::open(":memory:");
  migrate(db);
  setMeta(db, kMetaClockFloor, "not-a-number");
  const int64_t before = systemMs();
  CHECK(nowMs(db) >= before);
  setMeta(db, kMetaClockFloor, "-77");
  CHECK(nowMs(db) >= before);
}

TEST_CASE("sync clock: applying a remote change orders later local writes after it",
          "[sync][clock]") {
  Database db = Database::open(":memory:");
  migrate(db);
  db.prepare("INSERT INTO roots (id, path, enabled, added_at) VALUES ('r1', '/m', 1, 0)").step();
  ScanTrackInput in;
  in.rootId = "r1";
  in.path = "a.flac";
  in.title = "a";
  in.artist = "a";
  in.album = "a";
  in.albumArtist = "a";
  in.durationMs = 1000;
  in.size = 1;
  in.mtime = 1;
  std::string trackId;
  {
    auto txn = db.begin();
    trackId = upsertFromScan(db, in, 1, "dev-seed");
    txn.commit();
  }

  const int64_t remote = systemMs() + 2 * kHour; // 对端的时钟快两小时
  Change c;
  c.entity = std::string(kEntityFavorites);
  c.entityId = "remote-1";
  c.op = "upsert";
  c.rev = remote;
  c.updatedAt = remote;
  c.deviceId = "dev-fast";
  c.payload = Json{{"track", Json{{"title", "a"}, {"artist", "x"}, {"album", "a"},
                                  {"albumArtist", "a"}, {"durationMs", 1000}}},
                   {"addedAt", remote}};
  auto report = applyChanges(db, {c});
  CHECK(report.applied == 1);
  CHECK(floorOf(db) == remote);

  // 本机系统时间还比对端慢，但接下来的写入排在对端那条之后：LWW 不会把它压掉。
  {
    auto txn = db.begin();
    const int64_t local = nowMs(db);
    CHECK(local == remote + 1);
    addFavorite(db, trackId, trackRefOf(db, trackId), local, "dev-me");
    txn.commit();
  }
}
