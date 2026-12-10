// 覆盖 core/src/sync/（design.md §6.7 的 L1 合并逻辑，不含网络）和
// db/track_identity.h（§5.1 跨端身份）：
//   1) pullChanges：按 seq 增量、实体过滤、排除设备、limit、nextSeq；
//   2) 收藏 A → B：三级匹配落在本机的 track 上，客户端模式不回声；
//   3) LWW：晚的赢、重复判 duplicate、同时间比 device_id；
//   4) 服务器模式（echoToLog）：转发进 change_log、幂等、没有曲目也转发；
//   5) 挂起队列：未解析 → 进队列 → 曲目出现后 retryPending 落地；队列内 LWW；
//   6) 歌单 / 歌单项：建、改、排、删，未解析的歌单项以占位落库；
//   7) removeRoot 给收藏打墓碑（§12.1 那条「刻意没改」）；
//   8) 游标与 resetSyncState。
//
// 注意：TEST_CASE 名字一律 ASCII（design.md §16.7 第 4 条踩坑记录）。
#include "db/migrations.h"
#include "db/repo_changelog.h"
#include "db/repo_favorites.h"
#include "db/repo_history.h"
#include "db/repo_meta.h"
#include "db/repo_playlists.h"
#include "db/repo_roots.h"
#include "db/repo_tracks.h"
#include "db/track_identity.h"
#include "sync/apply.h"
#include "sync/pull.h"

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

// 用 upsertFromScan 插一首（它会给 tracks 写 change_log，正好验证 pull 的实体过滤）。
std::string addTrack(Database& db,
                     const std::string& title,
                     int64_t durationMs,
                     const std::string& sourceId = "",
                     const std::string& remoteId = "") {
  ScanTrackInput in;
  in.rootId = "r1";
  in.path = title + ".flac";
  in.title = title;
  in.artist = "Artist";
  in.album = "Album";
  in.albumArtist = "Artist";
  in.durationMs = durationMs;
  in.size = 10;
  in.mtime = 10;
  if (!sourceId.empty()) {
    in.sourceId = sourceId;
    in.remoteId = remoteId;
  }
  auto txn = db.begin();
  auto id = upsertFromScan(db, in, 1, "dev-seed");
  txn.commit();
  return id;
}

int64_t favoritesLogged(Database& db) {
  auto st = db.prepare("SELECT COUNT(*) FROM change_log WHERE entity = 'favorites'");
  st.step();
  return st.columnInt64(0);
}

} // namespace

// ---------------------------------------------------------------- identity

TEST_CASE("track identity: ref picks content id, then source, then fingerprint", "[sync]") {
  auto db = freshDb();
  auto plain = addTrack(db, "Song", 180'400);
  auto online = addTrack(db, "Online", 1000, "jamendo", "12345");
  auto hashed = addTrack(db, "Hashed", 1000);
  {
    auto st = db.prepare("UPDATE tracks SET content_id = 'ab12' WHERE id = ?");
    st.bindText(1, hashed);
    st.step();
  }

  CHECK(trackRefOf(db, hashed) == std::optional<std::string>("cid:ab12"));
  CHECK(trackRefOf(db, online) == std::optional<std::string>("src:jamendo:12345"));
  // 时长四舍五入到秒； artist 不参与指纹（§5.1：album_artist + album + title + 时长）。
  CHECK(trackRefOf(db, plain) == std::optional<std::string>("fp:Artist|Album|Song|180"));
  CHECK_FALSE(trackRefOf(db, "nope").has_value());

  auto hint = trackHintOf(db, plain);
  REQUIRE(hint.has_value());
  CHECK((*hint)["title"] == "Song");
  CHECK((*hint)["durationMs"] == 180'400);

  // 三级匹配：hint 来自另一台设备（track id 完全不同），照样找回本机的行。
  Json foreign = Json{{"contentId", nullptr},
                      {"sourceId", nullptr},
                      {"remoteId", nullptr},
                      {"title", "Song"},
                      {"artist", "Someone else"},
                      {"album", "Album"},
                      {"albumArtist", "Artist"},
                      {"durationMs", 179'000}};
  CHECK(resolveTrack(db, foreign) == std::optional<std::string>(plain));
  Json bySource = Json{{"title", "x"}, {"sourceId", "jamendo"}, {"remoteId", "12345"}};
  CHECK(resolveTrack(db, bySource) == std::optional<std::string>(online));
  Json byContent = Json{{"contentId", "ab12"}};
  CHECK(resolveTrack(db, byContent) == std::optional<std::string>(hashed));
  // 时长差 5s 超出容差；墓碑行不参与匹配。
  Json tooFar = foreign;
  tooFar["durationMs"] = 185'000;
  CHECK_FALSE(resolveTrack(db, tooFar).has_value());
  Json tombstoned = foreign;
  {
    auto st = db.prepare("UPDATE tracks SET deleted_at = 5 WHERE id = ?");
    st.bindText(1, plain);
    st.step();
  }
  CHECK_FALSE(resolveTrack(db, tombstoned).has_value());
  CHECK_FALSE(resolveTrack(db, Json::array()).has_value());
}

// -------------------------------------------------------------------- pull

TEST_CASE("pull: returns only user data after the cursor, in seq order, honoring limit", "[sync]") {
  auto db = freshDb();
  auto t = addTrack(db, "Song", 1000);
  auto txn = db.begin();
  addFavorite(db, t, trackRefOf(db, t), 100, "dev-a");
  auto p = createPlaylist(db, "Road", "A0", 101, "dev-a");
  txn.commit();

  auto all = pullChanges(db, 0, 500);
  REQUIRE(all.changes.size() == 2); // tracks 那一行不出：L1 只搬用户资料
  CHECK(all.changes[0].entity == "favorites");
  CHECK(all.changes[1].entity == "playlists");
  CHECK(all.latestSeq == 3); // 但「落后多少」按全局算

  auto one = pullChanges(db, 0, 1);
  REQUIRE(one.changes.size() == 1);
  CHECK(one.nextSeq == all.changes[0].seq);
  CHECK(one.latestSeq == all.latestSeq);

  auto rest = pullChanges(db, one.nextSeq, 500);
  REQUIRE(rest.changes.size() == 1);
  CHECK(rest.changes[0].seq > one.nextSeq);

  auto onlyPlaylists = pullChanges(db, 0, 500, {"playlists"});
  REQUIRE(onlyPlaylists.changes.size() == 1);
  CHECK(onlyPlaylists.changes[0].entityId == p);

  CHECK(pullChanges(db, 0, 500, {}, "dev-a").changes.empty());
  auto none = pullChanges(db, all.latestSeq, 500);
  CHECK(none.changes.empty());
  CHECK(none.nextSeq == all.latestSeq); // 游标可以安全前移
  CHECK_THROWS_AS(pullChanges(db, 0, 0), std::invalid_argument);
  CHECK_THROWS_AS(pullChanges(db, -1, 10), std::invalid_argument);
}

TEST_CASE("pull: payloads carry the snapshot the receiver needs", "[sync]") {
  auto db = freshDb();
  auto t = addTrack(db, "Song", 1000);
  auto txn = db.begin();
  addFavorite(db, t, std::nullopt, 100, "dev-a");
  removeFavorite(db, t, 200, "dev-a");
  txn.commit();

  auto pulled = pullChanges(db, 0, 500);
  REQUIRE(pulled.changes.size() == 2);
  REQUIRE(pulled.changes[0].payload.has_value());
  CHECK((*pulled.changes[0].payload)["track"]["title"] == "Song");
  CHECK((*pulled.changes[0].payload)["addedAt"] == 100);
  // delete 也带 hint：接收方要靠它找回自己的行。
  REQUIRE(pulled.changes[1].payload.has_value());
  CHECK((*pulled.changes[1].payload)["track"]["title"] == "Song");
  CHECK(pulled.changes[1].op == "delete");
}

// ------------------------------------------------------------------- apply

TEST_CASE("apply: a favorite from another device lands on the local copy of the track", "[sync]") {
  Database a = freshDb();
  Database b = freshDb();
  auto ta = addTrack(a, "Song", 180'000);
  auto tb = addTrack(b, "Song", 180'003); // 另一台设备解码出的时长差几毫秒
  auto txn = a.begin();
  addFavorite(a, ta, trackRefOf(a, ta), 1000, "dev-a");
  txn.commit();
  auto changes = pullChanges(a, 0, 500).changes;
  REQUIRE(changes.size() == 1);

  auto report = applyChanges(b, changes, ApplyOptions{false, 5});
  CHECK(report.applied == 1);
  CHECK(report.outcomes[0].status == ApplyStatus::kApplied);
  CHECK(getPullCursor(b) == 5);
  REQUIRE(getFavorite(b, tb).has_value());
  CHECK(isFavorite(b, tb));
  CHECK(getFavorite(b, tb)->deviceId == "dev-a");
  CHECK(getFavorite(b, tb)->updatedAt == 1000);
  CHECK(getFavorite(b, tb)->trackRef == std::optional<std::string>("fp:Artist|Album|Song|180"));
  // 客户端模式不回声：b 的 change_log 里不该多出这一条，否则下次推送会打转。
  CHECK(favoritesLogged(b) == 0);
  CHECK(pendingCount(b) == 0);

  // 再来一遍是重复。
  auto again = applyChanges(b, changes);
  CHECK(again.duplicate == 1);
  CHECK(again.applied == 0);
}

TEST_CASE("apply: LWW lets the newer version win and rejects the older one", "[sync]") {
  Database a = freshDb();
  Database b = freshDb();
  auto ta = addTrack(a, "Song", 180'000);
  auto tb = addTrack(b, "Song", 180'000);
  {
    auto txn = a.begin();
    addFavorite(a, ta, std::nullopt, 1000, "dev-a");
    txn.commit();
  }
  auto fav = pullChanges(a, 0, 500).changes;
  REQUIRE(fav.size() == 1);
  REQUIRE(applyChanges(b, fav).applied == 1);

  // b 取消收藏（更晚），a 应用这条 delete。
  int64_t unfavSeq = 0;
  {
    auto txn = b.begin();
    removeFavorite(b, tb, 2000, "dev-b");
    txn.commit();
    auto del = pullChanges(b, 0, 500).changes;
    REQUIRE(del.size() == 1);
    unfavSeq = del[0].seq;
    auto rep = applyChanges(a, del);
    CHECK(rep.applied == 1);
  }
  CHECK_FALSE(isFavorite(a, ta));
  REQUIRE(getFavorite(a, ta).has_value());
  CHECK(getFavorite(a, ta)->deletedAt == std::optional<int64_t>(2000));

  // a 自己那条更早的 upsert 再来一次（比如 b 离线期间攒着的旧变更）：判 stale。
  auto stale = applyChanges(a, fav);
  CHECK(stale.stale == 1);
  CHECK_FALSE(isFavorite(a, ta));
  CHECK(unfavSeq > 0);
}

TEST_CASE("apply: equal timestamps break the tie by device id", "[sync]") {
  Database b = freshDb();
  auto tb = addTrack(b, "Song", 180'000);
  {
    auto txn = b.begin();
    addFavorite(b, tb, std::nullopt, 1000, "dev-b");
    txn.commit();
  }
  Json hint = *trackHintOf(b, tb);
  auto make = [&](std::string dev, std::string op) {
    Change c;
    c.entity = "favorites";
    c.entityId = "x-" + dev;
    c.op = op;
    c.rev = 1;
    c.updatedAt = 1000;
    c.deviceId = dev;
    c.payload = Json{{"trackId", c.entityId}, {"track", hint}, {"addedAt", 1000}};
    return c;
  };
  // 字典序小的输。
  CHECK(applyChanges(b, {make("dev-a", "delete")}).stale == 1);
  CHECK(isFavorite(b, tb));
  // 字典序大的赢。
  CHECK(applyChanges(b, {make("dev-z", "delete")}).applied == 1);
  CHECK_FALSE(isFavorite(b, tb));
  CHECK(compareVersions(1, "a", 2, "z") == Verdict::kLocalWins);
  CHECK(compareVersions(2, "a", 1, "z") == Verdict::kRemoteWins);
  CHECK(compareVersions(1, "a", 1, "a") == Verdict::kSame);
}

TEST_CASE("apply: server mode relays into the change log and is idempotent", "[sync]") {
  Database a = freshDb();
  Database server = freshDb(); // 服务器上没有这首曲目
  auto ta = addTrack(a, "Song", 180'000);
  {
    auto txn = a.begin();
    addFavorite(a, ta, std::nullopt, 1000, "dev-a");
    txn.commit();
  }
  auto changes = pullChanges(a, 0, 500).changes;
  REQUIRE(changes.size() == 1);

  ApplyOptions echo{true, std::nullopt};
  echo.serverMode = true; // 服务器：没有这首也要转发，所以算 applied
  auto first = applyChanges(server, changes, echo);
  CHECK(first.applied == 1); // 服务器自己解析不出来，也要转发，所以算成功
  CHECK(pendingCount(server) == 1);
  auto relayed = pullChanges(server, 0, 500);
  REQUIRE(relayed.changes.size() == 1);
  CHECK(relayed.changes[0].entityId == ta);
  CHECK(relayed.changes[0].deviceId == "dev-a");
  CHECK(relayed.changes[0].rev == changes[0].rev);
  REQUIRE(relayed.changes[0].payload.has_value());
  CHECK((*relayed.changes[0].payload)["track"]["title"] == "Song");

  // 同一条再推一次：重复，不多写一行。
  auto second = applyChanges(server, changes, echo);
  CHECK(second.duplicate == 1);
  CHECK(pullChanges(server, 0, 500).changes.size() == 1);
  // 服务器回给 a 时可以把 a 自己的变更省掉。
  CHECK(pullChanges(server, 0, 500, {}, "dev-a").changes.empty());
}

TEST_CASE("apply: a favorite whose track is missing waits in the pending queue", "[sync]") {
  Database a = freshDb();
  Database b = freshDb(); // 还没有那首歌
  auto ta = addTrack(a, "Song", 180'000);
  {
    auto txn = a.begin();
    addFavorite(a, ta, std::nullopt, 1000, "dev-a");
    txn.commit();
  }
  auto fav = pullChanges(a, 0, 500).changes;
  REQUIRE(fav.size() == 1);
  auto rep = applyChanges(b, fav);
  CHECK(rep.unresolved == 1);
  CHECK(rep.outcomes[0].status == ApplyStatus::kUnresolved);
  CHECK(pendingCount(b) == 1);

  // 队列内 LWW：更晚的 delete 覆盖挂起的 upsert；更早的 upsert 不覆盖 delete。
  Change del = fav[0];
  del.op = "delete";
  del.updatedAt = 3000;
  del.rev = 2;
  applyChanges(b, {del});
  CHECK(pendingCount(b) == 1);
  auto st = b.prepare("SELECT payload FROM sync_pending");
  REQUIRE(st.step());
  CHECK(Json::parse(st.columnText(0))["op"] == "delete");
  Change old = fav[0];
  old.updatedAt = 500;
  applyChanges(b, {old});
  st = b.prepare("SELECT payload FROM sync_pending");
  REQUIRE(st.step());
  CHECK(Json::parse(st.columnText(0))["op"] == "delete");

  // 曲目到了（扫描完），重试落地：结果是墓碑，不是收藏。
  auto tb = addTrack(b, "Song", 180'010);
  CHECK(retryPending(b) == 1);
  CHECK(pendingCount(b) == 0);
  CHECK_FALSE(isFavorite(b, tb));
  REQUIRE(getFavorite(b, tb).has_value());
  CHECK(getFavorite(b, tb)->deletedAt == std::optional<int64_t>(3000));

  // 先挂起 upsert、曲目到了 → 收藏出现。
  Change up = fav[0];
  up.updatedAt = 4000;
  up.rev = 3;
  applyChanges(b, {up});
  CHECK(isFavorite(b, tb));
  CHECK(pendingCount(b) == 0);
}

TEST_CASE("apply: playlists and items travel by their own ids", "[sync]") {
  Database a = freshDb();
  Database b = freshDb();
  auto ta = addTrack(a, "Song", 180'000);
  auto tb = addTrack(b, "Song", 180'000);
  std::string playlist, item;
  {
    auto txn = a.begin();
    playlist = createPlaylist(a, "Road", "A0", 100, "dev-a");
    item = addItem(a, playlist, ta, trackRefOf(a, ta), "A0", 101, "dev-a");
    txn.commit();
  }
  auto create = pullChanges(a, 0, 500).changes;
  REQUIRE(create.size() == 2);
  REQUIRE(applyChanges(b, create).applied == 2);
  {
    auto txn = b.begin();
    // b 自己先改了个名（更早）：a 之后的改名要赢过它。
    renamePlaylist(b, playlist, "B's name", 2000, "dev-b");
    txn.commit();
  }
  {
    auto txn = a.begin();
    renamePlaylist(a, playlist, "Road trip", 5000, "dev-a");
    txn.commit();
  }
  auto renamed = pullChanges(a, 0, 500, {"playlists"}).changes;
  REQUIRE(renamed.size() == 2); // create（更早，stale）+ rename
  auto rep = applyChanges(b, renamed);
  CHECK(rep.applied == 1);
  CHECK(rep.stale == 1);
  REQUIRE(getPlaylistById(b, playlist).has_value());
  CHECK(getPlaylistById(b, playlist)->name == "Road trip");
  CHECK_FALSE(getPlaylistById(b, playlist)->deletedAt.has_value());

  // 歌单项落在 b 自己的曲目上，位置不变。
  auto items = listItems(b, playlist);
  REQUIRE(items.size() == 1);
  CHECK(items[0].id == item);
  CHECK(items[0].trackId == std::optional<std::string>(tb));
  CHECK(items[0].sortKey == "A0");

  // a 挪位置、b 应用。
  {
    auto txn = a.begin();
    addItem(a, playlist, ta, std::nullopt, "A1", 6000, "dev-a");
    moveItem(a, item, "A2", 7000, "dev-a");
    txn.commit();
  }
  applyChanges(b, pullChanges(a, 0, 500).changes);
  items = listItems(b, playlist);
  REQUIRE(items.size() == 2);
  CHECK(items[1].id == item);
  CHECK(items[1].sortKey == "A2");

  // a 删歌单、b 应用：歌单打墓碑，条目不再列出。
  {
    auto txn = a.begin();
    deletePlaylist(a, playlist, 9000, "dev-a");
    txn.commit();
  }
  auto deleted = applyChanges(b, pullChanges(a, 0, 500).changes);
  CHECK(deleted.failed == 0);
  CHECK(listPlaylists(b).empty());
  REQUIRE(getPlaylistById(b, playlist).has_value());
  CHECK(getPlaylistById(b, playlist)->deletedAt == std::optional<int64_t>(9000));
}

TEST_CASE("apply: an item whose track is unknown lands as a placeholder and resolves later", "[sync]") {
  Database a = freshDb();
  Database b = freshDb();
  auto ta = addTrack(a, "Song", 180'000);
  std::string playlist, item;
  {
    auto txn = a.begin();
    playlist = createPlaylist(a, "Road", "A0", 100, "dev-a");
    item = addItem(a, playlist, ta, trackRefOf(a, ta), "A0", 101, "dev-a");
    txn.commit();
  }
  auto changes = pullChanges(a, 0, 500).changes;
  REQUIRE(changes.size() == 2);
  auto rep = applyChanges(b, changes);
  CHECK(rep.applied == 1);  // 歌单
  CHECK(rep.unresolved == 1); // 歌单项
  auto items = listItems(b, playlist);
  REQUIRE(items.size() == 1);
  CHECK_FALSE(items[0].trackId.has_value());
  CHECK(items[0].trackRef == std::optional<std::string>("fp:Artist|Album|Song|180"));
  CHECK(pendingCount(b) == 1);

  auto tb = addTrack(b, "Song", 180'000);
  SECTION("the present playlist item resolves") {
    CHECK(retryPending(b) == 1);
    items = listItems(b, playlist);
    REQUIRE(items.size() == 1);
    CHECK(items[0].trackId == std::optional<std::string>(tb));
    CHECK(pendingCount(b) == 0);
  }
  SECTION("a failed retry leaves its pending entry") {
    auto erase = b.prepare("DELETE FROM playlists WHERE id = ?");
    erase.bindText(1, playlist);
    erase.step();
    CHECK(retryPending(b) == 0);
    CHECK(pendingCount(b) == 1);
  }
}

TEST_CASE("apply: an item for a playlist that never arrived is reported, not dropped", "[sync]") {
  Database b = freshDb();
  Change c;
  c.entity = "playlist_items";
  c.entityId = "item-1";
  c.op = "upsert";
  c.updatedAt = 1;
  c.deviceId = "dev-a";
  c.payload = Json{{"playlistId", "ghost"}, {"sortKey", "A0"}};
  auto rep = applyChanges(b, {c});
  CHECK(rep.failed == 1);
  CHECK(rep.outcomes[0].error == "playlist not found: ghost");
  auto st = b.prepare("SELECT COUNT(*) FROM playlist_items");
  st.step();
  CHECK(st.columnInt64(0) == 0);
}

TEST_CASE("apply: cursors move with the batch and resetSyncState clears everything", "[sync]") {
  auto db = freshDb();
  CHECK(getPullCursor(db) == 0);
  CHECK(getPushCursor(db) == 0);
  Change c;
  c.entity = "favorites";
  c.entityId = "x";
  c.op = "upsert";
  c.updatedAt = 1;
  c.deviceId = "dev-a";
  c.payload = Json{{"track", Json{{"title", "nope"}}}};
  applyChanges(db, {c}, ApplyOptions{false, 5});
  CHECK(getPullCursor(db) == 5);
  setPushCursor(db, 7);
  CHECK(getPushCursor(db) == 7);
  CHECK(pendingCount(db) == 1);
  resetSyncState(db);
  CHECK(getPullCursor(db) == 0);
  CHECK(getPushCursor(db) == 0);
  CHECK(pendingCount(db) == 0);
}

TEST_CASE("change: wire format round-trips and rejects bad shapes", "[sync]") {
  Change c;
  c.seq = 9;
  c.entity = "playlists";
  c.entityId = "p";
  c.op = "rename";
  c.rev = 1;
  c.updatedAt = 2;
  c.deviceId = "d";
  c.payload = Json{{"name", "n"}};
  auto j = changeToJson(c);
  CHECK(j["seq"] == 9);
  CHECK(j["payload"]["name"] == "n");
  c.op = "upsert";
  j = changeToJson(c);
  auto back = changeFromJson(j);
  CHECK(back.entityId == "p");
  CHECK(back.updatedAt == 2);
  CHECK(back.payload.has_value());
  CHECK_THROWS_AS(changeFromJson(Json::array()), std::runtime_error);
  CHECK_THROWS_AS(changeFromJson(Json{{"entity", "favorites"}}), std::runtime_error);
  CHECK_THROWS_AS(changeFromJson(Json{{"entity", "favorites"}, {"entityId", "x"}, {"op", "rename"},
                                     {"rev", 1}, {"updatedAt", 1}, {"deviceId", "d"}}),
                  std::runtime_error);
  CHECK(isSyncEntity("favorites"));
  CHECK_FALSE(isSyncEntity("tracks"));
}

TEST_CASE("repo_roots: removeRoot with deleteTracks tombstones the favorites under it", "[sync]") {
  auto db = freshDb();
  auto t = addTrack(db, "Song", 1000);
  std::string other;
  {
    auto txn = db.begin();
    other = addRoot(db, "/other", 1);
    addFavorite(db, t, std::nullopt, 100, "dev");
    txn.commit();
  }
  auto rootId = getRootByPath(db, "/m");
  REQUIRE(rootId.has_value());
  {
    auto txn = db.begin();
    removeRoot(db, rootId->id, /*deleteTracks=*/true, 500, "dev");
    txn.commit();
  }
  auto st = db.prepare(
      "SELECT COUNT(*) FROM change_log WHERE entity = 'favorites' AND op = 'delete'");
  st.step();
  CHECK(st.columnInt64(0) == 1);
  // 快照里带 hint：别的设备靠它找回自己的行（必须赶在曲目打墓碑之前生成）。
  auto pulled = pullChanges(db, 0, 500, {"favorites"});
  REQUIRE(pulled.changes.size() == 2); // 收藏时的 upsert + 这次的 delete
  const Change* del = &pulled.changes[1];
  REQUIRE(del->op == "delete");
  REQUIRE(del->payload.has_value());
  CHECK((*del->payload)["track"]["title"] == "Song");
  CHECK_FALSE(other.empty());
}

TEST_CASE("repo_roots: removeRoot without deleteTracks leaves no favorite tombstone", "[sync]") {
  auto db = freshDb();
  auto t = addTrack(db, "Song", 1000);
  {
    auto txn = db.begin();
    addFavorite(db, t, std::nullopt, 100, "dev");
    txn.commit();
  }
  auto rootId = getRootByPath(db, "/m");
  REQUIRE(rootId.has_value());
  {
    auto txn = db.begin();
    removeRoot(db, rootId->id, /*deleteTracks=*/false, 500, "dev");
    txn.commit();
  }
  CHECK(favoritesLogged(db) == 1); // 只有收藏时写的那条 upsert
}

TEST_CASE("migrations: 003 backfills snapshots into change_log rows written before sync", "[sync][migrations]") {
  // 同步落地之前（schema 2）写的行只有 rev/updated_at，没有 payload。
  Database db = Database::open(":memory:");
  migrate(db, 2);
  db.prepare("INSERT INTO roots (id, path, enabled, added_at) VALUES ('r1', '/m', 1, 0)").step();
  // schema 2 没有 migration 005 的 group_key。这里直接造旧版曲目行，
  // 避免调用当前 upsertFromScan 去写尚不存在的新列。
  auto addLegacyTrack = [&](const std::string& id, const std::string& title,
                            int64_t addedAt) {
    auto st = db.prepare(
        "INSERT INTO tracks(id,root_id,path,title,artist,album,album_artist,duration_ms,"
        "size,mtime,added_at,rev,updated_at,device_id) "
        "VALUES(?,'r1',?,?,'Artist','Album','Artist',180000,4096,1,?,0,?,'dev')");
    st.bindText(1, id);
    st.bindText(2, id + ".mp3");
    st.bindText(3, title);
    st.bindInt64(4, addedAt);
    st.bindInt64(5, addedAt);
    st.step();
    return id;
  };
  addLegacyTrack("legacy-song", "Song", 1000);
  auto other = addLegacyTrack("legacy-other", "Other", 2000);
  {
    auto txn = db.begin();
    // 歌单也直接造：现在的 createPlaylist 会写 migration 006 的 local_only 列。
    db.prepare("INSERT INTO playlists (id, name, sort_key, created_at, rev, updated_at, device_id, "
               "deleted_at) VALUES ('legacy-playlist', 'Road', 'A0', 100, 0, 100, 'dev', NULL)")
        .step();
    append(db, "playlists", "legacy-playlist", ChangeOp::kUpsert, 0, 100, "dev",
           Json{{"id", "legacy-playlist"},
                {"name", "Road"},
                {"sortKey", "A0"},
                {"createdAt", 100}});
    // 收藏行同样直接造：现在的 addFavorite 生成 hint 时要查 roots.kind（迁移 005
    // 才有的列），在 schema 2 的库上跑不了；旧版本写出来的行本来就没有 payload。
    auto fav = db.prepare("INSERT INTO favorites (track_id, track_ref, added_at, rev, updated_at, "
                          "device_id, deleted_at) VALUES (?, NULL, 300, 0, 300, 'dev', NULL)");
    fav.bindText(1, other);
    fav.step();
    auto log = db.prepare("INSERT INTO change_log (entity, entity_id, op, rev, updated_at, device_id, "
                          "payload) VALUES ('favorites', ?, 'upsert', 0, 300, 'dev', NULL)");
    log.bindText(1, other);
    log.step();
    txn.commit();
  }
  // 抹掉 upsert 的快照，模拟旧版本写出来的行。
  db.prepare("UPDATE change_log SET payload = NULL WHERE entity IN ('favorites', 'playlists')").step();
  {
    auto st = db.prepare("SELECT COUNT(*) FROM change_log WHERE entity = 'favorites' AND payload IS NULL");
    st.step();
    REQUIRE(st.columnInt64(0) == 1);
  }

  REQUIRE(currentSchemaVersion(db) == 2);
  migrate(db);
  CHECK(currentSchemaVersion(db) == 9);

  auto pulled = pullChanges(db, 0, 500);
  bool sawPlaylist = false, sawFavorite = false;
  for (const auto& c : pulled.changes) {
    REQUIRE(c.payload.has_value());
    if (c.entity == "playlists") {
      sawPlaylist = true;
      CHECK((*c.payload)["name"] == "Road");
      CHECK((*c.payload)["sortKey"] == "A0");
      CHECK((*c.payload)["createdAt"] == 100);
    } else if (c.entity == "favorites") {
      sawFavorite = true;
      CHECK((*c.payload)["addedAt"] == 300);
      CHECK((*c.payload)["track"]["title"] == "Other");
    }
  }
  CHECK(sawPlaylist);
  CHECK(sawFavorite);

  // 行已经不在的（比如随 root 级联删掉的收藏）补不了：留 NULL，接收方报 failed。
  db.prepare("INSERT INTO change_log (entity, entity_id, op, rev, updated_at, device_id, payload) "
             "VALUES ('favorites', 'gone', 'delete', 1, 1, 'dev', NULL)").step();
  {
    auto txn = db.begin();
    db.prepare("PRAGMA user_version = 3").step();
    txn.commit();
    // 只重跑 003：004 是 ALTER TABLE，不幂等，不能再跑一遍。
    REQUIRE_NOTHROW(migrate(db, 3));
  }
  auto st = db.prepare("SELECT payload IS NULL FROM change_log WHERE entity_id = 'gone'");
  REQUIRE(st.step());
  CHECK(st.columnInt64(0) == 1);
  CHECK(currentSchemaVersion(db) == 3);
}

// ---- history / playstate（sync/change.h 里两条常量的注释）----

Change historyChange(const std::string& trackId, const Json& hint, int64_t playedAt,
                     const std::string& device) {
  Change c;
  c.entity = "history";
  c.entityId = "h-7";
  c.op = "upsert";
  c.rev = playedAt;
  c.updatedAt = playedAt;
  c.deviceId = device;
  c.payload = Json{{"trackId", trackId}, {"playedAt", playedAt}, {"positionMs", 1200}, {"track", hint}};
  return c;
}

Change playStateChange(const Json& hint, int64_t positionMs, int64_t updatedAt,
                       const std::string& device) {
  Change c;
  c.entity = "playstate";
  c.entityId = "ps";
  c.op = "upsert";
  c.rev = updatedAt;
  c.updatedAt = updatedAt;
  c.deviceId = device;
  c.payload = Json{{"positionMs", positionMs}, {"track", hint}};
  return c;
}

TEST_CASE("apply: history entries are appended once per (device, playedAt, track)", "[sync]") {
  Database a = freshDb();
  Database b = freshDb();
  auto ta = addTrack(a, "Song", 180'000);
  auto tb = addTrack(b, "Song", 180'000);
  auto hint = *trackHintOf(a, ta);

  auto first = applyChanges(b, {historyChange(ta, hint, 5000, "dev-a")});
  CHECK(first.applied == 1);
  auto rows = listHistory(b, 0, 10);
  REQUIRE(rows.size() == 1);
  CHECK(rows[0].trackId == std::optional<std::string>(tb)); // 落在 B 自己的曲目上
  CHECK(rows[0].playedAt == 5000);
  CHECK(rows[0].positionMs == 1200);
  CHECK(rows[0].deviceId == "dev-a");

  // 重推是重复；同一设备另一时刻、或另一设备同一时刻，都是新的历史。
  CHECK(applyChanges(b, {historyChange(ta, hint, 5000, "dev-a")}).duplicate == 1);
  CHECK(applyChanges(b, {historyChange(ta, hint, 6000, "dev-a")}).applied == 1);
  CHECK(applyChanges(b, {historyChange(ta, hint, 5000, "dev-b")}).applied == 1);
  CHECK(listHistory(b, 0, 10).size() == 3);
}

TEST_CASE("apply: history for a song this library lacks lands by reference; with none it fails",
          "[sync]") {
  Database b = freshDb();
  Json hint = Json{{"title", "Ghost"}, {"album", "Album"}, {"albumArtist", "Artist"},
                   {"durationMs", 1000}};
  // 有 trackRef：解析不出曲目也落得下（track_ref 存引用串）。
  Change withRef = historyChange("x", hint, 1000, "dev-a");
  withRef.payload = Json{{"trackRef", "src:jamendo:42"}, {"playedAt", 1000}, {"track", hint}};
  CHECK(applyChanges(b, {withRef}).applied == 1);
  auto rows = listHistory(b, 0, 10);
  REQUIRE(rows.size() == 1);
  CHECK_FALSE(rows[0].trackId.has_value());
  CHECK(rows[0].trackRef == std::optional<std::string>("src:jamendo:42"));

  // 既解析不出、又没引用：落不下，报失败。
  Change bare = historyChange("x", hint, 2000, "dev-a");
  bare.payload = Json{{"playedAt", 2000}, {"track", hint}};
  auto r = applyChanges(b, {bare});
  CHECK(r.failed == 1);
  CHECK_FALSE(r.outcomes[0].error.empty());
  CHECK(listHistory(b, 0, 10).size() == 1);
}

TEST_CASE("apply: play state is LWW by updated_at; unknown songs wait in the pending queue",
          "[sync]") {
  Database a = freshDb();
  Database b = freshDb();
  auto ta = addTrack(a, "Song", 180'000);
  auto tb = addTrack(b, "Song", 180'000);
  auto hint = *trackHintOf(a, ta);
  {
    auto txn = b.begin();
    savePlayState(b, tb, 1000, 1000, "dev-b"); // 本机已有一个更早的进度
    txn.commit();
  }

  CHECK(applyChanges(b, {playStateChange(hint, 9000, 2000, "dev-a")}).applied == 1);
  REQUIRE(getPlayState(b, tb).has_value());
  CHECK(getPlayState(b, tb)->positionMs == 9000);
  CHECK(getPlayState(b, tb)->deviceId == "dev-a");

  // 更早的变更输；一模一样的是重复。
  CHECK(applyChanges(b, {playStateChange(hint, 1000, 1500, "dev-a")}).stale == 1);
  CHECK(applyChanges(b, {playStateChange(hint, 9000, 2000, "dev-a")}).duplicate == 1);
  CHECK(getPlayState(b, tb)->positionMs == 9000);

  // 本机没有的歌：客户端进挂起队列；服务器模式算 applied（要转发）。
  Json ghost = Json{{"title", "Ghost"}, {"album", "Album"}, {"albumArtist", "Artist"}, {"durationMs", 1}};
  CHECK(applyChanges(b, {playStateChange(ghost, 1, 3000, "dev-a")}).unresolved == 1);
  CHECK(pendingCount(b) == 1);
  ApplyOptions server{true, std::nullopt};
  server.serverMode = true;
  CHECK(applyChanges(b, {playStateChange(ghost, 1, 3000, "dev-a")}, server).applied == 1);
  // 没有 hint 的进度变更落不下。
  Change bare = playStateChange(hint, 1, 4000, "dev-a");
  bare.payload = Json{{"positionMs", 1}};
  CHECK(applyChanges(b, {bare}).failed == 1);
}
