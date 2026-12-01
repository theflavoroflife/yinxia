// 覆盖 core/src/backup/（FR-6.5 备份 / 恢复，design.md §6.9）：
//   1) A 导出 → B 导入：收藏 / 歌单条目按三级身份落到 B 自己的曲目上，历史追加、
//      进度 LWW；导入的东西回声进 B 的 change_log（会继续同步出去）；
//   2) 幂等：再导一遍全是 duplicate，历史不重复；
//   3) LWW：B 上更新的改动不被旧备份盖掉；
//   4) B 没有那首歌：进挂起队列；
//   5) 格式不对报 invalid_arg。
//
// 注意：TEST_CASE 名字一律 ASCII（design.md §16.7 第 4 条踩坑记录）。
#include "backup/backup.h"

#include <string>

#include <catch2/catch_test_macros.hpp>

#include "db/migrations.h"
#include "db/repo_favorites.h"
#include "db/repo_history.h"
#include "db/repo_playlists.h"
#include "db/repo_tracks.h"
#include "db/track_identity.h"
#include "sync/apply.h"

using namespace yinxia::db;
using yinxia::Json;
using yinxia::backup::exportBackup;
using yinxia::backup::importBackup;

namespace {

Database freshDb() {
  Database db = Database::open(":memory:");
  migrate(db);
  db.prepare("INSERT INTO roots (id, path, enabled, added_at) VALUES ('r1', '/m', 1, 0)").step();
  return db;
}

std::string addTrack(Database& db, const std::string& title) {
  ScanTrackInput in;
  in.rootId = "r1";
  in.path = title + ".flac";
  in.title = title;
  in.artist = "Artist";
  in.album = "Album";
  in.albumArtist = "Artist";
  in.durationMs = 180'000;
  in.size = 10;
  in.mtime = 10;
  auto txn = db.begin();
  auto id = upsertFromScan(db, in, 1, "dev-seed");
  txn.commit();
  return id;
}

struct Seeded {
  std::string song;
  std::string other;
  std::string playlist;
  std::string item;
};

Seeded seedA(Database& a) {
  Seeded s;
  s.song = addTrack(a, "Song");
  s.other = addTrack(a, "Other");
  auto txn = a.begin();
  addFavorite(a, s.song, trackRefOf(a, s.song), 1000, "dev-a");
  s.playlist = createPlaylist(a, "Road", "A0", 1100, "dev-a");
  s.item = addItem(a, s.playlist, s.song, trackRefOf(a, s.song), "A0", 1200, "dev-a");
  appendHistory(a, s.song, std::nullopt, 1300, 5000, "dev-a");
  appendHistory(a, s.other, std::nullopt, 1400, 0, "dev-a");
  savePlayState(a, s.song, 42'000, 1500, "dev-a");
  txn.commit();
  return s;
}

Seeded seedB(Database& b) {
  Seeded s;
  s.song = addTrack(b, "Song");
  s.other = addTrack(b, "Other");
  return s;
}

int64_t count(Database& db, const std::string& sql) {
  auto st = db.prepare(sql);
  st.step();
  return st.columnInt64(0);
}

} // namespace

TEST_CASE("backup: export then import lands everything on the other library's own tracks",
          "[backup]") {
  Database a = freshDb();
  Database b = freshDb();
  Seeded sa = seedA(a);
  Seeded sb = seedB(b);

  Json backup = exportBackup(a);
  CHECK(backup["format"] == "yinxia-backup");
  CHECK(backup["favorites"].size() == 1);
  CHECK(backup["playlists"].size() == 1);
  CHECK(backup["playlistItems"].size() == 1);
  CHECK(backup["playHistory"].size() == 2);
  CHECK(backup["playState"].size() == 1);
  CHECK(backup["favorites"][0]["track"]["title"] == "Song");

  auto r = importBackup(b, backup, "dev-b", 9999);
  CHECK(r.favorites == 1);
  CHECK(r.applied == 3); // 收藏 + 歌单 + 条目
  CHECK(r.failed == 0);
  CHECK(r.unresolved == 0);
  CHECK(r.historyAdded == 2);
  CHECK(r.playStatesApplied == 1);

  // 落在 B 自己的曲目上（id 不同、身份相同）。
  CHECK(isFavorite(b, sb.song));
  CHECK_FALSE(isFavorite(b, sb.other));
  REQUIRE(getPlaylistById(b, sa.playlist).has_value());
  CHECK(getPlaylistById(b, sa.playlist)->name == "Road");
  auto items = listItems(b, sa.playlist);
  REQUIRE(items.size() == 1);
  CHECK(items[0].trackId == std::optional<std::string>(sb.song));
  CHECK(count(b, "SELECT COUNT(*) FROM play_history") == 2);
  REQUIRE(getPlayState(b, sb.song).has_value());
  CHECK(getPlayState(b, sb.song)->positionMs == 42'000);

  // 回声进 B 的 change_log：别的设备能同步到。
  CHECK(count(b, "SELECT COUNT(*) FROM change_log WHERE device_id = 'dev-a'") == 3);
}

TEST_CASE("backup: importing twice is idempotent", "[backup]") {
  Database a = freshDb();
  Database b = freshDb();
  seedA(a);
  seedB(b);
  auto backup = exportBackup(a);
  importBackup(b, backup, "dev-b", 9999);

  auto again = importBackup(b, backup, "dev-b", 10'000);
  CHECK(again.applied == 0);
  CHECK(again.duplicate == 3);
  CHECK(again.historyAdded == 0);
  CHECK(count(b, "SELECT COUNT(*) FROM play_history") == 2);
  CHECK(count(b, "SELECT COUNT(*) FROM change_log WHERE device_id = 'dev-a'") == 3);
}

TEST_CASE("backup: newer local edits win over the backup (LWW)", "[backup]") {
  Database a = freshDb();
  Database b = freshDb();
  Seeded sa = seedA(a);
  Seeded sb = seedB(b);
  // B 上已经有同一个 id 的歌单，但改过名、时间更晚（比如两台设备都导过同一份
  // 旧备份、B 后来自己改了）：备份里的旧名不能盖回来。
  {
    auto txn = b.begin();
    auto ins = b.prepare(
        "INSERT INTO playlists (id, name, sort_key, created_at, rev, updated_at, device_id, deleted_at) "
        "VALUES (?, 'Newer name', 'A0', 1, 5, 99000, 'dev-b', NULL)");
    ins.bindText(1, sa.playlist);
    ins.step();
    txn.commit();
  }
  auto r = importBackup(b, exportBackup(a), "dev-b", 100'000);
  CHECK(r.stale == 1);
  CHECK(r.applied == 2); // 收藏 + 条目
  CHECK(getPlaylistById(b, sa.playlist)->name == "Newer name");
  CHECK(isFavorite(b, sb.song));
}

TEST_CASE("backup: songs missing on this library wait in the pending queue", "[backup]") {
  Database a = freshDb();
  Database b = freshDb(); // 空库：一首都没有
  Seeded sa = seedA(a);
  auto r = importBackup(b, exportBackup(a), "dev-b", 9999);
  CHECK(r.applied == 1);  // 歌单本身不依赖曲目
  CHECK(r.unresolved == 2); // 收藏 + 条目
  CHECK(r.failed == 0);
  CHECK(yinxia::sync::pendingCount(b) == 2);
  REQUIRE(getPlaylistById(b, sa.playlist).has_value());
  auto items = listItems(b, sa.playlist);
  REQUIRE(items.size() == 1);
  CHECK_FALSE(items[0].trackId.has_value()); // 占位
  // 历史和进度落不下（play_state 要 track_id），但不算失败。
  CHECK(r.historyAdded == 0);
  CHECK(r.playStatesApplied == 0);
  CHECK(count(b, "SELECT COUNT(*) FROM play_history") == 0);
}

TEST_CASE("backup: a wrong file is rejected with invalid_arg", "[backup]") {
  Database b = freshDb();
  CHECK_THROWS_AS(importBackup(b, Json{{"format", "something-else"}}, "dev-b", 1),
                  std::runtime_error);
  CHECK_THROWS_AS(importBackup(b, Json::array(), "dev-b", 1), std::runtime_error);
  CHECK_THROWS_AS(importBackup(b, Json{{"format", "yinxia-backup"}, {"version", 99}}, "dev-b", 1),
                  std::runtime_error);
  // 空备份：什么都不做，也不抛。
  auto r = importBackup(b, Json{{"format", "yinxia-backup"}, {"version", 1}}, "dev-b", 1);
  CHECK(r.applied == 0);
  CHECK(r.failed == 0);
}
