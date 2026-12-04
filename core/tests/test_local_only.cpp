// 覆盖「仅本机歌单」（design.md §19.11 / D12）和投递箱的作者游标（§19.10.6）：
//   1) 仅本机歌单及其条目的任何写入都不进 change_log（业务表照写）；
//   2) 同步 → 仅本机：只写一条 op=detach 的变更，之后不再有；
//   3) 对端收到 detach：同 id 的歌单标成仅本机、条目保留；之后关于它的任何入站
//      变更（改名 / 删除 / 条目增删）一律判 stale；
//   4) 仅本机 → 同步：换新 id 整份重建；对端上多出一个新歌单，旧的那份照旧仅本机；
//   5) 备份带着仅本机歌单走（导出带 localOnly，导入原样建、不回声）；本机已有同
//      id 歌单的不动；
//   6) ApplyOptions::peerCursor：只往前走，整批回滚时不动。
//
// 注意：TEST_CASE 名字一律 ASCII（design.md §16.7 第 4 条踩坑记录）。
#include "backup/backup.h"
#include "db/migrations.h"
#include "db/repo_changelog.h"
#include "db/repo_favorites.h"
#include "db/repo_playlists.h"
#include "db/repo_tracks.h"
#include "db/track_identity.h"
#include "sync/apply.h"
#include "sync/change.h"
#include "sync/pull.h"

#include <stdexcept>
#include <string>
#include <vector>

#include <catch2/catch_test_macros.hpp>

using yinxia::Json;
using namespace yinxia::db;
using namespace yinxia::sync;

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

int64_t count(Database& db, const std::string& sql) {
  auto st = db.prepare(sql);
  st.step();
  return st.columnInt64(0);
}

// 歌单和歌单项在 change_log 里的行数（曲目扫描也会写 change_log，所以按实体数）。
int64_t playlistRowsLogged(Database& db) {
  return count(db, "SELECT COUNT(*) FROM change_log WHERE entity IN ('playlists', 'playlist_items')");
}

// 把 a 的 change_log 里 seq > after 的歌单 / 歌单项变更应用到 b（客户端模式：不回声）。
ApplyReport ship(Database& a, Database& b, int64_t after = 0) {
  auto pulled = pullChanges(a, after, 500,
                            {std::string(kEntityPlaylists), std::string(kEntityPlaylistItems)});
  return applyChanges(b, pulled.changes);
}

struct Seeded {
  std::string song;
  std::string playlist;
  std::string item;
};

// 一个同步中的歌单「Mix」，里面一首歌。
Seeded seedSynced(Database& db) {
  Seeded s;
  s.song = addTrack(db, "Song");
  auto txn = db.begin();
  s.playlist = createPlaylist(db, "Mix", "A0", 1000, "dev-a");
  s.item = addItem(db, s.playlist, s.song, trackRefOf(db, s.song), "A0", 1100, "dev-a");
  txn.commit();
  return s;
}

Change makeChange(std::string entity, std::string id, std::string op, int64_t rev, int64_t updatedAt,
                  Json payload) {
  Change c;
  c.entity = std::move(entity);
  c.entityId = std::move(id);
  c.op = std::move(op);
  c.rev = rev;
  c.updatedAt = updatedAt;
  c.deviceId = "dev-a";
  c.payload = std::move(payload);
  return c;
}

int64_t peerSeq(Database& db, const std::string& deviceId) {
  auto st = db.prepare("SELECT last_seq FROM sync_peers WHERE device_id = ?");
  st.bindText(1, deviceId);
  if (!st.step()) return -1;
  return st.columnInt64(0);
}

} // namespace

TEST_CASE("local only: a local-only playlist and its items never reach the change log",
          "[sync][local_only]") {
  auto db = freshDb();
  auto song = addTrack(db, "Song");
  std::string id;
  std::string item;
  {
    auto txn = db.begin();
    id = createPlaylist(db, "Private", "A0", 1000, "dev-a", /*localOnly=*/true);
    item = addItem(db, id, song, trackRefOf(db, song), "A0", 1100, "dev-a");
    renamePlaylist(db, id, "Secret", 1200, "dev-a");
    movePlaylist(db, id, "B0", 1300, "dev-a");
    moveItem(db, item, "A1", 1400, "dev-a");
    removeItem(db, item, 1500, "dev-a");
    addItem(db, id, song, trackRefOf(db, song), "A0", 1600, "dev-a");
    txn.commit();
  }
  CHECK(playlistRowsLogged(db) == 0);

  // 业务表照写。
  auto rec = getPlaylistById(db, id);
  REQUIRE(rec.has_value());
  CHECK(rec->localOnly);
  CHECK(rec->name == "Secret");
  CHECK(rec->sortKey == "B0");
  CHECK(listItems(db, id).size() == 1);

  {
    auto txn = db.begin();
    deletePlaylist(db, id, 1700, "dev-a");
    txn.commit();
  }
  REQUIRE(getPlaylistById(db, id)->deletedAt.has_value());
  CHECK(playlistRowsLogged(db) == 0);
}

TEST_CASE("local only: switching a synced playlist to local only writes one detach and nothing after",
          "[sync][local_only]") {
  auto db = freshDb();
  auto song = addTrack(db, "Song");
  std::string id;
  {
    auto txn = db.begin();
    id = createPlaylist(db, "Mix", "A0", 1000, "dev-a");
    addItem(db, id, song, trackRefOf(db, song), "A0", 1100, "dev-a");
    txn.commit();
  }
  REQUIRE(playlistRowsLogged(db) == 2);

  {
    auto txn = db.begin();
    CHECK(setPlaylistLocalOnly(db, id, true, 1200, "dev-a") == id);
    // 已经是仅本机：不重复写 detach。
    CHECK(setPlaylistLocalOnly(db, id, true, 1250, "dev-a") == id);
    renamePlaylist(db, id, "Renamed", 1300, "dev-a");
    addItem(db, id, song, trackRefOf(db, song), "A1", 1400, "dev-a");
    txn.commit();
  }
  // 2 条原有 + 1 条 detach；改名和加歌都没有。
  REQUIRE(playlistRowsLogged(db) == 3);
  auto st = db.prepare(
      "SELECT entity_id, op, payload FROM change_log WHERE entity = 'playlists' ORDER BY seq DESC LIMIT 1");
  REQUIRE(st.step());
  CHECK(st.columnText(0) == id);
  CHECK(st.columnText(1) == "detach");
  CHECK(Json::parse(st.columnText(2)) == Json{{"id", id}});
  REQUIRE(getPlaylistById(db, id).has_value());
  CHECK(getPlaylistById(db, id)->localOnly);
  CHECK(getPlaylistById(db, id)->name == "Renamed");
}

TEST_CASE("local only: detach marks the peer copy and every later remote change to it is stale",
          "[sync][local_only]") {
  auto a = freshDb();
  auto b = freshDb();
  Seeded sa = seedSynced(a);
  addTrack(b, "Song"); // b 自己的曲目行，身份和 a 的那首相同
  REQUIRE(ship(a, b).applied == 2);

  {
    auto txn = a.begin();
    setPlaylistLocalOnly(a, sa.playlist, true, 2000, "dev-a");
    txn.commit();
  }
  auto report = ship(a, b);
  REQUIRE(report.applied == 1);
  auto peer = getPlaylistById(b, sa.playlist);
  REQUIRE(peer.has_value());
  CHECK(peer->localOnly);
  CHECK(peer->name == "Mix");
  CHECK(listItems(b, sa.playlist).size() == 1); // 不删、不动条目

  // 「一旦解除，永不再合」：改名、删除、条目增删，不管多新都判 stale。
  auto rename = makeChange(std::string(kEntityPlaylists), sa.playlist, "upsert", 9, 3000,
                           Json{{"id", sa.playlist},
                                {"name", "New name"},
                                {"sortKey", "A0"},
                                {"createdAt", 1000}});
  auto remove = makeChange(std::string(kEntityPlaylists), sa.playlist, "delete", 10, 3100,
                           Json{{"id", sa.playlist}, {"name", "Mix"}, {"sortKey", "A0"}});
  auto addItem = makeChange(std::string(kEntityPlaylistItems), "item-new", "upsert", 0, 3200,
                            Json{{"id", "item-new"},
                                 {"playlistId", sa.playlist},
                                 {"trackId", nullptr},
                                 {"trackRef", "fp:Artist|Album|Song|180"},
                                 {"sortKey", "A1"},
                                 {"addedAt", 3200}});
  auto delItem = makeChange(std::string(kEntityPlaylistItems), sa.item, "delete", 3, 3300,
                            Json{{"id", sa.item}, {"playlistId", sa.playlist}, {"sortKey", "A0"}});
  auto later = applyChanges(b, {rename, remove, addItem, delItem});
  CHECK(later.applied == 0);
  CHECK(later.stale == 4);
  CHECK(listItems(b, sa.playlist).size() == 1);
  peer = getPlaylistById(b, sa.playlist);
  REQUIRE(peer.has_value());
  CHECK(peer->name == "Mix");
  CHECK_FALSE(peer->deletedAt.has_value());

  // 本机没有这个歌单时收到 detach：忽略，不建行、不报错。
  auto c = freshDb();
  auto orphan = applyChanges(c, {makeChange(std::string(kEntityPlaylists), "ghost", "detach", 1, 100,
                                            Json{{"id", "ghost"}})});
  CHECK(orphan.applied == 0);
  CHECK(orphan.duplicate == 1);
  CHECK_FALSE(getPlaylistById(c, "ghost").has_value());

  // 再发一次 detach：幂等。
  auto again = applyChanges(b, {makeChange(std::string(kEntityPlaylists), sa.playlist, "detach", 5, 9000,
                                           Json{{"id", sa.playlist}})});
  CHECK(again.duplicate == 1);
}

TEST_CASE("local only: turning sync back on rebuilds the playlist under a new id",
          "[sync][local_only]") {
  auto a = freshDb();
  auto b = freshDb();
  Seeded sa = seedSynced(a);
  addTrack(b, "Song");
  REQUIRE(ship(a, b).applied == 2);
  {
    auto txn = a.begin();
    setPlaylistLocalOnly(a, sa.playlist, true, 2000, "dev-a");
    txn.commit();
  }
  REQUIRE(ship(a, b).applied == 1);
  const int64_t afterDetach = latestSeq(a);

  // 仅本机期间 a 上照常改：加一首、改个名。这些 b 永远看不到。
  auto other = addTrack(a, "Other");
  std::string newItem;
  std::string newId;
  const int64_t loggedBefore = playlistRowsLogged(a);
  {
    auto txn = a.begin();
    newItem = addItem(a, sa.playlist, other, trackRefOf(a, other), "A1", 2100, "dev-a");
    renamePlaylist(a, sa.playlist, "My Mix", 2200, "dev-a");
    newId = setPlaylistLocalOnly(a, sa.playlist, false, 2300, "dev-a");
    txn.commit();
  }
  CHECK(newId != sa.playlist);
  CHECK_FALSE(getPlaylistById(a, sa.playlist).has_value()); // 旧行物理删除
  auto rebuilt = getPlaylistById(a, newId);
  REQUIRE(rebuilt.has_value());
  CHECK_FALSE(rebuilt->localOnly);
  CHECK(rebuilt->name == "My Mix");
  CHECK(rebuilt->sortKey == "A0");
  CHECK(rebuilt->createdAt == 1000);
  auto items = listItems(a, newId);
  REQUIRE(items.size() == 2);
  CHECK(items[0].sortKey == "A0");
  CHECK(items[1].sortKey == "A1");
  CHECK(items[0].trackRef == std::optional<std::string>("fp:Artist|Album|Song|180"));
  // 整份发布：歌单 1 条 + 条目 2 条，全是新 id；旧 id 名下仍然只有当初那 1 条 upsert。
  REQUIRE(playlistRowsLogged(a) == loggedBefore + 3);
  CHECK(count(a, "SELECT COUNT(*) FROM change_log WHERE entity_id = '" + sa.playlist + "' AND op <> 'detach'") == 1);

  // b 上：旧歌单照旧仅本机，另外多出一个新歌单。b 没有「Other」那首：条目先以占位
  // 落下（unresolved），位置不丢。
  auto report = ship(a, b, afterDetach);
  CHECK(report.applied == 2);
  CHECK(report.unresolved == 1);
  auto oldOnB = getPlaylistById(b, sa.playlist);
  REQUIRE(oldOnB.has_value());
  CHECK(oldOnB->localOnly);
  CHECK(oldOnB->name == "Mix");
  CHECK(listItems(b, sa.playlist).size() == 1);
  auto newOnB = getPlaylistById(b, newId);
  REQUIRE(newOnB.has_value());
  CHECK_FALSE(newOnB->localOnly);
  CHECK(listItems(b, newId).size() == 2);
}

TEST_CASE("local only: backup carries local-only playlists without echoing them", "[backup][local_only]") {
  auto a = freshDb();
  auto b = freshDb();
  auto songA = addTrack(a, "Song");
  auto songB = addTrack(b, "Song");
  std::string id;
  std::string itemId;
  {
    auto txn = a.begin();
    id = createPlaylist(a, "Private", "A0", 1000, "dev-a", /*localOnly=*/true);
    itemId = addItem(a, id, songA, trackRefOf(a, songA), "A0", 1100, "dev-a");
    txn.commit();
  }
  Json backup = yinxia::backup::exportBackup(a);
  REQUIRE(backup["playlists"].size() == 1);
  CHECK(backup["playlists"][0]["localOnly"] == true);

  auto report = yinxia::backup::importBackup(b, backup, "dev-b", 9999);
  CHECK(report.failed == 0);
  CHECK(report.applied == 2); // 歌单 + 条目，原样建出来
  auto imported = getPlaylistById(b, id);
  REQUIRE(imported.has_value());
  CHECK(imported->localOnly);
  CHECK(imported->name == "Private");
  auto items = listItems(b, id);
  REQUIRE(items.size() == 1);
  CHECK(items[0].id == itemId);
  CHECK(items[0].trackId == std::optional<std::string>(songB)); // 落在 b 自己的曲目上
  // 不回声：它不该出现在任何人的 change_log 里。
  CHECK(playlistRowsLogged(b) == 0);

  // 再导一遍：什么都不重复建。
  auto again = yinxia::backup::importBackup(b, backup, "dev-b", 9999);
  CHECK(again.failed == 0);
  CHECK(again.applied == 0);
  CHECK(listItems(b, id).size() == 1);

  // 本机已经有同 id 的同步歌单（比如从更早的备份导过）：不动它，也不改成仅本机。
  auto c = freshDb();
  addTrack(c, "Song");
  {
    auto txn = c.begin();
    auto ins = c.prepare(
        "INSERT INTO playlists (id, name, sort_key, created_at, rev, updated_at, device_id, deleted_at) "
        "VALUES (?, 'Mine', 'B0', 1, 0, 1, 'dev-c', NULL)");
    ins.bindText(1, id);
    ins.step();
    txn.commit();
  }
  auto kept = yinxia::backup::importBackup(c, backup, "dev-c", 9999);
  CHECK(kept.failed == 0);
  CHECK(kept.applied == 0);
  auto mine = getPlaylistById(c, id);
  REQUIRE(mine.has_value());
  CHECK_FALSE(mine->localOnly);
  CHECK(mine->name == "Mine");
  CHECK(listItems(c, id).empty());
}

TEST_CASE("sync: peer cursor only moves forward and stays put when the batch rolls back",
          "[sync][local_only]") {
  auto db = freshDb();
  auto song = addTrack(db, "Song");
  CHECK(peerSeq(db, "dev-a") == -1); // 还没有这个对端

  auto good = makeChange(std::string(kEntityFavorites), "fav-1", "upsert", 1, 1000,
                         Json{{"trackRef", "fp:Artist|Album|Song|180"},
                              {"addedAt", 1000},
                              {"track",
                               Json{{"title", "Song"},
                                    {"artist", "Artist"},
                                    {"album", "Album"},
                                    {"albumArtist", "Artist"},
                                    {"durationMs", 180000}}}});
  {
    ApplyOptions opts;
    opts.peerCursor = ApplyOptions::PeerCursor{"dev-a", 7};
    REQUIRE(applyChanges(db, {good}, opts).applied == 1);
  }
  CHECK(peerSeq(db, "dev-a") == 7);

  // 往回走的不生效。
  {
    ApplyOptions opts;
    opts.peerCursor = ApplyOptions::PeerCursor{"dev-a", 3};
    applyChanges(db, {good}, opts);
  }
  CHECK(peerSeq(db, "dev-a") == 7);

  // 不带 peerCursor 的调用不碰它。
  applyChanges(db, {good});
  CHECK(peerSeq(db, "dev-a") == 7);

  // requireComplete + 失败：整批回滚，游标也不动。
  auto broken = makeChange(std::string(kEntityFavorites), "fav-2", "upsert", 1, 2000, Json(nullptr));
  {
    ApplyOptions opts;
    opts.requireComplete = true;
    opts.peerCursor = ApplyOptions::PeerCursor{"dev-a", 9};
    auto report = applyChanges(db, {broken}, opts);
    REQUIRE(report.failed == 1);
  }
  CHECK(peerSeq(db, "dev-a") == 7);
  REQUIRE(isFavorite(db, song));
}

TEST_CASE("sync: changeFromJson accepts detach and still rejects other ops", "[sync][local_only]") {
  auto c = changeFromJson(Json{{"entity", "playlists"},
                               {"entityId", "p1"},
                               {"op", "detach"},
                               {"rev", 3},
                               {"updatedAt", 100},
                               {"deviceId", "dev-a"},
                               {"payload", Json{{"id", "p1"}}}});
  CHECK(c.op == "detach");
  try {
    changeFromJson(Json{{"entity", "playlists"},
                        {"entityId", "p1"},
                        {"op", "merge"},
                        {"rev", 3},
                        {"updatedAt", 100},
                        {"deviceId", "dev-a"}});
    FAIL("changeFromJson must reject an unknown op");
  } catch (const std::runtime_error& e) {
    CHECK(std::string(e.what()) == "invalid_arg: change.op must be upsert, delete or detach");
  }
}
