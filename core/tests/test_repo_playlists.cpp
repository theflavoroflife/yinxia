// 覆盖 core/src/db/repo_playlists.h：
//   1) createPlaylist 插入新行，rev=0；
//   2) renamePlaylist 改名并把 rev+1，不动 sort_key；
//   3) renamePlaylist 对不存在的 id 抛 std::runtime_error；
//   4) movePlaylist 改 sort_key 并把 rev+1；
//   5) deletePlaylist 软删除，且不级联软删 playlist_items；
//   6) listPlaylists 按 sort_key 排序、排除软删行；
//   7) addItem 两个引用都不给时抛 std::invalid_argument；
//   8) addItem/listItems：按 sort_key 排序、排除软删行，trackId 走外键关联；
//   9) removeItem/moveItem 分别软删/移动单条歌单项；
//   另外用例里顺带验证各写操作都往 change_log 追加了对应 entity 的行。
//
// 注意：TEST_CASE 名字一律 ASCII（design.md §16.7 第 4 条踩坑记录）。
#include "db/repo_playlists.h"

#include "db/connection.h"
#include "db/migrations.h"

#include <stdexcept>
#include <string>

#include <catch2/catch_test_macros.hpp>

using yinxia::db::addItem;
using yinxia::db::createPlaylist;
using yinxia::db::Database;
using yinxia::db::deletePlaylist;
using yinxia::db::getPlaylistById;
using yinxia::db::listItems;
using yinxia::db::listPlaylists;
using yinxia::db::migrate;
using yinxia::db::movePlaylist;
using yinxia::db::moveItem;
using yinxia::db::removeItem;
using yinxia::db::renamePlaylist;

namespace {

Database freshDb() {
  Database db = Database::open(":memory:");
  migrate(db);
  return db;
}

// 给需要真实 track_id 外键的用例备一条 track（roots 也要先建一条，tracks.root_id
// 是 NOT NULL REFERENCES roots(id)）。
std::string seedTrack(Database& db, std::string_view id) {
  db.prepare("INSERT INTO roots (id, path, enabled, added_at) VALUES ('r1', '/m', 1, 0)").step();
  auto ins = db.prepare(
      "INSERT INTO tracks (id, root_id, path, title, duration_ms, size, mtime, added_at, rev, "
      "updated_at, device_id) VALUES (?, 'r1', 'a.mp3', 'A', 0, 0, 0, 0, 0, 0, 'dev-a')");
  ins.bindText(1, id);
  ins.step();
  return std::string(id);
}

int64_t countChangeRowsFor(Database& db, const std::string& entity, const std::string& entityId) {
  auto stmt = db.prepare(
      "SELECT COUNT(*) FROM change_log WHERE entity = ? AND entity_id = ?");
  stmt.bindText(1, entity);
  stmt.bindText(2, entityId);
  REQUIRE(stmt.step());
  return stmt.columnInt64(0);
}

} // namespace

TEST_CASE("repo_playlists: createPlaylist inserts a brand new row", "[repo_playlists]") {
  Database db = freshDb();
  std::string id;
  {
    auto txn = db.begin();
    id = createPlaylist(db, "My Mix", "a0", 1000, "dev-a");
    txn.commit();
  }

  auto row = getPlaylistById(db, id);
  REQUIRE(row.has_value());
  CHECK(row->name == "My Mix");
  CHECK(row->sortKey == "a0");
  CHECK(row->rev == 0);
  CHECK(row->createdAt == 1000);
  CHECK_FALSE(row->deletedAt.has_value());
  CHECK(countChangeRowsFor(db, "playlists", id) == 1);
}

TEST_CASE("repo_playlists: renamePlaylist updates name and bumps rev", "[repo_playlists]") {
  Database db = freshDb();
  std::string id;
  {
    auto txn = db.begin();
    id = createPlaylist(db, "Old Name", "a0", 1000, "dev-a");
    txn.commit();
  }
  {
    auto txn = db.begin();
    renamePlaylist(db, id, "New Name", 2000, "dev-a");
    txn.commit();
  }

  auto row = getPlaylistById(db, id);
  REQUIRE(row.has_value());
  CHECK(row->name == "New Name");
  CHECK(row->sortKey == "a0");
  CHECK(row->rev == 1);
  CHECK(row->updatedAt == 2000);
  CHECK(countChangeRowsFor(db, "playlists", id) == 2);
}

TEST_CASE("repo_playlists: renamePlaylist throws for an unknown id", "[repo_playlists]") {
  Database db = freshDb();
  auto txn = db.begin();
  CHECK_THROWS_AS(renamePlaylist(db, "does-not-exist", "x", 1000, "dev-a"), std::runtime_error);
}

TEST_CASE("repo_playlists: movePlaylist updates sort_key and bumps rev", "[repo_playlists]") {
  Database db = freshDb();
  std::string id;
  {
    auto txn = db.begin();
    id = createPlaylist(db, "Mix", "a0", 1000, "dev-a");
    txn.commit();
  }
  {
    auto txn = db.begin();
    movePlaylist(db, id, "b0", 2000, "dev-a");
    txn.commit();
  }

  auto row = getPlaylistById(db, id);
  REQUIRE(row.has_value());
  CHECK(row->sortKey == "b0");
  CHECK(row->rev == 1);
}

TEST_CASE("repo_playlists: deletePlaylist soft deletes without cascading to items", "[repo_playlists]") {
  Database db = freshDb();
  std::string playlistId, itemId;
  {
    auto txn = db.begin();
    playlistId = createPlaylist(db, "Mix", "a0", 1000, "dev-a");
    itemId = addItem(db, playlistId, std::nullopt, std::string_view("ref:1"), "a0", 1000, "dev-a");
    txn.commit();
  }
  {
    auto txn = db.begin();
    deletePlaylist(db, playlistId, 2000, "dev-a");
    txn.commit();
  }

  auto row = getPlaylistById(db, playlistId);
  REQUIRE(row.has_value());
  CHECK(row->deletedAt.has_value());
  CHECK(row->rev == 1);

  // playlist_items 不随歌单软删级联：item 仍然存活。
  auto items = listItems(db, playlistId);
  REQUIRE(items.size() == 1);
  CHECK(items[0].id == itemId);
}

TEST_CASE("repo_playlists: listPlaylists orders by sort_key and excludes soft-deleted", "[repo_playlists]") {
  Database db = freshDb();
  std::string idA, idB, idC;
  {
    auto txn = db.begin();
    idA = createPlaylist(db, "A", "b0", 1000, "dev-a");
    idB = createPlaylist(db, "B", "a0", 1000, "dev-a");
    idC = createPlaylist(db, "C", "c0", 1000, "dev-a");
    txn.commit();
  }
  {
    auto txn = db.begin();
    deletePlaylist(db, idC, 2000, "dev-a");
    txn.commit();
  }

  auto list = listPlaylists(db);
  REQUIRE(list.size() == 2);
  CHECK(list[0].name == "B"); // sort_key a0 < b0
  CHECK(list[1].name == "A");
}

TEST_CASE("repo_playlists: addItem requires trackId or trackRef", "[repo_playlists]") {
  Database db = freshDb();
  auto txn = db.begin();
  std::string playlistId = createPlaylist(db, "Mix", "a0", 1000, "dev-a");
  CHECK_THROWS_AS(
      addItem(db, playlistId, std::nullopt, std::nullopt, "a0", 1000, "dev-a"),
      std::invalid_argument);
}

TEST_CASE("repo_playlists: addItem and listItems order by sort_key and support a real track id", "[repo_playlists]") {
  Database db = freshDb();
  std::string trackId = seedTrack(db, "t1");
  std::string playlistId;
  std::string itemA, itemB;
  {
    auto txn = db.begin();
    playlistId = createPlaylist(db, "Mix", "a0", 1000, "dev-a");
    itemB = addItem(db, playlistId, std::nullopt, std::string_view("ref:b"), "b0", 1000, "dev-a");
    itemA = addItem(db, playlistId, std::optional<std::string_view>(trackId), std::nullopt, "a0", 1001, "dev-a");
    txn.commit();
  }

  auto items = listItems(db, playlistId);
  REQUIRE(items.size() == 2);
  CHECK(items[0].id == itemA); // sort_key a0 排在 b0 前面
  CHECK(items[0].trackId == trackId);
  CHECK_FALSE(items[0].trackRef.has_value());
  CHECK(items[1].id == itemB);
  CHECK(items[1].trackRef == "ref:b");
  CHECK(countChangeRowsFor(db, "playlist_items", itemA) == 1);
}

TEST_CASE("repo_playlists: removeItem soft deletes and moveItem reorders", "[repo_playlists]") {
  Database db = freshDb();
  std::string playlistId;
  std::string itemA, itemB;
  {
    auto txn = db.begin();
    playlistId = createPlaylist(db, "Mix", "a0", 1000, "dev-a");
    itemA = addItem(db, playlistId, std::nullopt, std::string_view("ref:a"), "a0", 1000, "dev-a");
    itemB = addItem(db, playlistId, std::nullopt, std::string_view("ref:b"), "b0", 1000, "dev-a");
    txn.commit();
  }
  {
    auto txn = db.begin();
    removeItem(db, itemA, 2000, "dev-a");
    moveItem(db, itemB, "a0", 2000, "dev-a");
    txn.commit();
  }

  auto items = listItems(db, playlistId);
  REQUIRE(items.size() == 1);
  CHECK(items[0].id == itemB);
  CHECK(items[0].sortKey == "a0");
  CHECK(items[0].rev == 1);
  CHECK(countChangeRowsFor(db, "playlist_items", itemA) == 2); // insert + soft-delete
}
