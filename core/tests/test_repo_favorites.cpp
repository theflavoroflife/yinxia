// 覆盖 core/src/db/repo_favorites.h：
//   1) addFavorite 首次收藏插入新行，rev=0；
//   2) 对已收藏的曲目再次 addFavorite：rev+1，added_at 不变（不把它顶到列表最前）；
//   3) removeFavorite 软删除；之后 addFavorite 复活并刷新 added_at；
//   4) removeFavorite 对从未收藏过的 track_id 抛 std::runtime_error；
//   5) isFavorite 对"没收藏过"/"收藏中"/"已取消"三种状态的返回值；
//   6) getFavorite 能查到墓碑行，查不到的 id 返回 nullopt；
//   7) listFavorites 按 added_at 倒序、排除已取消的行。
//
// 注意：TEST_CASE 名字一律 ASCII（design.md §16.7 第 4 条踩坑记录）。
#include "db/repo_favorites.h"

#include "db/connection.h"
#include "db/migrations.h"

#include <stdexcept>
#include <string>

#include <catch2/catch_test_macros.hpp>

using yinxia::db::addFavorite;
using yinxia::db::Database;
using yinxia::db::getFavorite;
using yinxia::db::isFavorite;
using yinxia::db::listFavorites;
using yinxia::db::migrate;
using yinxia::db::removeFavorite;

namespace {

// favorites.track_id 是 REFERENCES tracks(id)，而 connection.cpp 打开了
// foreign_keys=ON，所以每条用例都得先有真实的 roots + tracks 行。
Database freshDb() {
  Database db = Database::open(":memory:");
  migrate(db);
  db.prepare("INSERT INTO roots (id, path, enabled, added_at) VALUES ('r1', '/m', 1, 0)").step();
  return db;
}

void seedTrack(Database& db, std::string_view id, std::string_view path) {
  auto ins = db.prepare(
      "INSERT INTO tracks (id, root_id, path, title, duration_ms, size, mtime, added_at, rev, "
      "updated_at, device_id) VALUES (?, 'r1', ?, 'T', 0, 0, 0, 0, 0, 0, 'dev-a')");
  ins.bindText(1, id);
  ins.bindText(2, path);
  ins.step();
}

int64_t countChangeRowsFor(Database& db, const std::string& entityId) {
  auto stmt = db.prepare(
      "SELECT COUNT(*) FROM change_log WHERE entity = 'favorites' AND entity_id = ?");
  stmt.bindText(1, entityId);
  REQUIRE(stmt.step());
  return stmt.columnInt64(0);
}

} // namespace

TEST_CASE("repo_favorites: addFavorite inserts a brand new row", "[repo_favorites]") {
  Database db = freshDb();
  seedTrack(db, "t1", "a.mp3");
  {
    auto txn = db.begin();
    CHECK(addFavorite(db, "t1", std::nullopt, 1000, "dev-a") == 0);
    txn.commit();
  }

  auto row = getFavorite(db, "t1");
  REQUIRE(row.has_value());
  CHECK(row->trackId == "t1");
  CHECK_FALSE(row->trackRef.has_value());
  CHECK(row->addedAt == 1000);
  CHECK(row->updatedAt == 1000);
  CHECK(row->rev == 0);
  CHECK(row->deviceId == "dev-a");
  CHECK_FALSE(row->deletedAt.has_value());
  CHECK(isFavorite(db, "t1"));
  CHECK(countChangeRowsFor(db, "t1") == 1);
}

TEST_CASE("repo_favorites: re-adding an active favorite bumps rev but keeps added_at", "[repo_favorites]") {
  Database db = freshDb();
  seedTrack(db, "t1", "a.mp3");
  {
    auto txn = db.begin();
    addFavorite(db, "t1", std::nullopt, 1000, "dev-a");
    txn.commit();
  }
  {
    auto txn = db.begin();
    CHECK(addFavorite(db, "t1", std::string_view("ref:1"), 2000, "dev-b") == 1);
    txn.commit();
  }

  auto row = getFavorite(db, "t1");
  REQUIRE(row.has_value());
  CHECK(row->addedAt == 1000); // 不被顶到列表最前
  CHECK(row->updatedAt == 2000);
  CHECK(row->rev == 1);
  CHECK(row->trackRef == "ref:1");
  CHECK(row->deviceId == "dev-b");
  CHECK(countChangeRowsFor(db, "t1") == 2);
}

TEST_CASE("repo_favorites: removeFavorite then addFavorite revives and refreshes added_at", "[repo_favorites]") {
  Database db = freshDb();
  seedTrack(db, "t1", "a.mp3");
  {
    auto txn = db.begin();
    addFavorite(db, "t1", std::nullopt, 1000, "dev-a");
    txn.commit();
  }
  {
    auto txn = db.begin();
    removeFavorite(db, "t1", 2000, "dev-a");
    txn.commit();
  }

  auto removed = getFavorite(db, "t1");
  REQUIRE(removed.has_value());
  REQUIRE(removed->deletedAt.has_value());
  CHECK(*removed->deletedAt == 2000);
  CHECK(removed->rev == 1);
  CHECK_FALSE(isFavorite(db, "t1"));

  {
    auto txn = db.begin();
    CHECK(addFavorite(db, "t1", std::nullopt, 3000, "dev-a") == 2);
    txn.commit();
  }

  auto revived = getFavorite(db, "t1");
  REQUIRE(revived.has_value());
  CHECK_FALSE(revived->deletedAt.has_value());
  CHECK(revived->addedAt == 3000); // 重新收藏算一次新的收藏行为
  CHECK(revived->rev == 2);
  CHECK(isFavorite(db, "t1"));
  CHECK(countChangeRowsFor(db, "t1") == 3); // add + remove + re-add
}

TEST_CASE("repo_favorites: removeFavorite throws when the track was never favorited", "[repo_favorites]") {
  Database db = freshDb();
  seedTrack(db, "t1", "a.mp3");
  auto txn = db.begin();
  CHECK_THROWS_AS(removeFavorite(db, "t1", 1000, "dev-a"), std::runtime_error);
}

TEST_CASE("repo_favorites: isFavorite is false for unknown and for cancelled tracks", "[repo_favorites]") {
  Database db = freshDb();
  seedTrack(db, "t1", "a.mp3");
  CHECK_FALSE(isFavorite(db, "t1"));       // 从没收藏过
  CHECK_FALSE(isFavorite(db, "nope"));     // 连 track 都不存在
  {
    auto txn = db.begin();
    addFavorite(db, "t1", std::nullopt, 1000, "dev-a");
    txn.commit();
  }
  CHECK(isFavorite(db, "t1"));
  {
    auto txn = db.begin();
    removeFavorite(db, "t1", 2000, "dev-a");
    txn.commit();
  }
  CHECK_FALSE(isFavorite(db, "t1"));
}

TEST_CASE("repo_favorites: getFavorite returns nullopt for an unknown track id", "[repo_favorites]") {
  Database db = freshDb();
  CHECK_FALSE(getFavorite(db, "does-not-exist").has_value());
}

TEST_CASE("repo_favorites: listFavorites is newest-first and skips cancelled rows", "[repo_favorites]") {
  Database db = freshDb();
  seedTrack(db, "t1", "a.mp3");
  seedTrack(db, "t2", "b.mp3");
  seedTrack(db, "t3", "c.mp3");
  {
    auto txn = db.begin();
    addFavorite(db, "t1", std::nullopt, 1000, "dev-a");
    addFavorite(db, "t2", std::nullopt, 3000, "dev-a");
    addFavorite(db, "t3", std::nullopt, 2000, "dev-a");
    txn.commit();
  }
  {
    auto txn = db.begin();
    removeFavorite(db, "t3", 4000, "dev-a");
    txn.commit();
  }

  auto list = listFavorites(db);
  REQUIRE(list.size() == 2);
  CHECK(list[0].trackId == "t2"); // added_at 3000
  CHECK(list[1].trackId == "t1"); // added_at 1000
}

TEST_CASE("repo_favorites: tracks in one group share a single favorite", "[repo_favorites]") {
  Database db = freshDb();
  seedTrack(db, "local", "a.mp3");
  seedTrack(db, "remote", "b.mp3");
  db.prepare("UPDATE tracks SET group_key='fp:same' WHERE id IN ('local','remote')").step();

  {
    auto txn = db.begin();
    addFavorite(db, "remote", std::nullopt, 1000, "dev-a");
    txn.commit();
  }
  CHECK(isFavorite(db, "local"));
  CHECK(isFavorite(db, "remote"));
  const auto list = listFavorites(db);
  REQUIRE(list.size() == 1);

  {
    auto txn = db.begin();
    removeFavorite(db, "local", 2000, "dev-a");
    txn.commit();
  }
  CHECK_FALSE(isFavorite(db, "local"));
  CHECK_FALSE(isFavorite(db, "remote"));
}
