// 覆盖 core/src/db/repo_history.h：
//   1) appendHistory 返回自增 id、字段原样写入；
//   2) 同一首歌可以追加多条（只追加、不去重）；
//   3) appendHistory 两个引用都不给时抛 std::invalid_argument；
//   4) listHistory 按 played_at 倒序 + id 倒序兜底，并支持分页；
//   5) clearHistory(nullopt) 全清、clearHistory(before) 只清旧记录，都返回删除行数；
//   6) savePlayState 插入/覆盖同一 track 的位置，getPlayState 查不到返回 nullopt；
//   7) clearPlayState 删除后再查为 nullopt，对不存在的行是 no-op 不抛异常；
//   8) 历史与播放位置都不往 change_log 写（§14.2 的例外，本轮确认的设计）。
//
// 注意：TEST_CASE 名字一律 ASCII（design.md §16.7 第 4 条踩坑记录）。
#include "db/repo_history.h"

#include "db/connection.h"
#include "db/migrations.h"

#include <stdexcept>
#include <string>

#include <catch2/catch_test_macros.hpp>

using yinxia::db::appendHistory;
using yinxia::db::clearHistory;
using yinxia::db::clearPlayState;
using yinxia::db::Database;
using yinxia::db::getPlayState;
using yinxia::db::listHistory;
using yinxia::db::migrate;
using yinxia::db::savePlayState;

namespace {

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

int64_t countChangeRows(Database& db) {
  auto stmt = db.prepare("SELECT COUNT(*) FROM change_log");
  REQUIRE(stmt.step());
  return stmt.columnInt64(0);
}

} // namespace

TEST_CASE("repo_history: appendHistory returns the new rowid and stores every field", "[repo_history]") {
  Database db = freshDb();
  seedTrack(db, "t1", "a.mp3");

  int64_t id = 0;
  {
    auto txn = db.begin();
    id = appendHistory(db, std::string_view("t1"), std::nullopt, 1000, 42, "dev-a");
    txn.commit();
  }
  CHECK(id > 0);

  auto list = listHistory(db, 0, 10);
  REQUIRE(list.size() == 1);
  CHECK(list[0].id == id);
  CHECK(list[0].trackId == "t1");
  CHECK_FALSE(list[0].trackRef.has_value());
  CHECK(list[0].playedAt == 1000);
  CHECK(list[0].positionMs == 42);
  CHECK(list[0].deviceId == "dev-a");
  CHECK(countChangeRows(db) == 0); // 历史不进同步流水
}

TEST_CASE("repo_history: the same track can be appended repeatedly", "[repo_history]") {
  Database db = freshDb();
  seedTrack(db, "t1", "a.mp3");
  {
    auto txn = db.begin();
    appendHistory(db, std::string_view("t1"), std::nullopt, 1000, 0, "dev-a");
    appendHistory(db, std::string_view("t1"), std::nullopt, 2000, 0, "dev-a");
    txn.commit();
  }
  CHECK(listHistory(db, 0, 10).size() == 2);
}

TEST_CASE("repo_history: appendHistory requires trackId or trackRef", "[repo_history]") {
  Database db = freshDb();
  auto txn = db.begin();
  CHECK_THROWS_AS(
      appendHistory(db, std::nullopt, std::nullopt, 1000, 0, "dev-a"),
      std::invalid_argument);
}

TEST_CASE("repo_history: listHistory is newest-first and paginates", "[repo_history]") {
  Database db = freshDb();
  seedTrack(db, "t1", "a.mp3");
  seedTrack(db, "t2", "b.mp3");
  int64_t firstAt1000 = 0, secondAt1000 = 0;
  {
    auto txn = db.begin();
    firstAt1000 = appendHistory(db, std::string_view("t1"), std::nullopt, 1000, 0, "dev-a");
    secondAt1000 = appendHistory(db, std::string_view("t2"), std::nullopt, 1000, 0, "dev-a");
    appendHistory(db, std::string_view("t1"), std::nullopt, 3000, 0, "dev-a");
    txn.commit();
  }

  auto page1 = listHistory(db, 0, 2);
  REQUIRE(page1.size() == 2);
  CHECK(page1[0].playedAt == 3000);
  CHECK(page1[1].id == secondAt1000); // played_at 相同按 id 倒序

  auto page2 = listHistory(db, 2, 2);
  REQUIRE(page2.size() == 1);
  CHECK(page2[0].id == firstAt1000);
}

TEST_CASE("repo_history: clearHistory removes everything or only rows before a cutoff", "[repo_history]") {
  Database db = freshDb();
  seedTrack(db, "t1", "a.mp3");
  {
    auto txn = db.begin();
    appendHistory(db, std::string_view("t1"), std::nullopt, 1000, 0, "dev-a");
    appendHistory(db, std::string_view("t1"), std::nullopt, 2000, 0, "dev-a");
    appendHistory(db, std::string_view("t1"), std::nullopt, 3000, 0, "dev-a");
    txn.commit();
  }

  {
    auto txn = db.begin();
    CHECK(clearHistory(db, 2500) == 2); // 删掉 1000 和 2000
    txn.commit();
  }
  auto left = listHistory(db, 0, 10);
  REQUIRE(left.size() == 1);
  CHECK(left[0].playedAt == 3000);

  {
    auto txn = db.begin();
    CHECK(clearHistory(db, std::nullopt) == 1);
    txn.commit();
  }
  CHECK(listHistory(db, 0, 10).empty());
}

TEST_CASE("repo_history: savePlayState inserts then overwrites the same track", "[repo_history]") {
  Database db = freshDb();
  seedTrack(db, "t1", "a.mp3");

  CHECK_FALSE(getPlayState(db, "t1").has_value());
  {
    auto txn = db.begin();
    savePlayState(db, "t1", 5000, 1000, "dev-a");
    txn.commit();
  }
  auto first = getPlayState(db, "t1");
  REQUIRE(first.has_value());
  CHECK(first->positionMs == 5000);
  CHECK(first->updatedAt == 1000);

  {
    auto txn = db.begin();
    savePlayState(db, "t1", 9000, 2000, "dev-b");
    txn.commit();
  }
  auto second = getPlayState(db, "t1");
  REQUIRE(second.has_value());
  CHECK(second->positionMs == 9000);
  CHECK(second->updatedAt == 2000);
  CHECK(second->deviceId == "dev-b");
  CHECK(countChangeRows(db) == 0);
}

TEST_CASE("repo_history: clearPlayState deletes the row and is a no-op when missing", "[repo_history]") {
  Database db = freshDb();
  seedTrack(db, "t1", "a.mp3");
  {
    auto txn = db.begin();
    savePlayState(db, "t1", 5000, 1000, "dev-a");
    txn.commit();
  }
  {
    auto txn = db.begin();
    clearPlayState(db, "t1");
    clearPlayState(db, "never-saved"); // 不存在也不抛
    txn.commit();
  }
  CHECK_FALSE(getPlayState(db, "t1").has_value());
}
