// 覆盖 core/src/db/repo_changelog.h（design.md §14.2）：
//   1) append() 把各字段原样写进 change_log，ChangeOp 正确映射成 TEXT；
//   2) payload 为空时落 NULL，非空时原样可解析回等价 JSON；
//   3) repo_changelog 本身不管理事务——和业务表写在同一个 Transaction 里，
//      未 commit 时随事务一起回滚（验证"同一事务"这条约定在调用方那边真的成立）；
//   4) 多次 append() 的 seq 按插入顺序递增。
//
// 注意：TEST_CASE 名字一律 ASCII（design.md §16.7 第 4 条踩坑记录）。
#include "db/repo_changelog.h"

#include "db/connection.h"
#include "db/migrations.h"

#include <string>

#include <catch2/catch_test_macros.hpp>

using yinxia::Json;
using yinxia::db::append;
using yinxia::db::ChangeOp;
using yinxia::db::Database;
using yinxia::db::migrate;

namespace {

Database freshDb() {
  Database db = Database::open(":memory:");
  migrate(db);
  return db;
}

struct ChangeRow {
  std::string entity;
  std::string entityId;
  std::string op;
  int64_t rev = 0;
  int64_t updatedAt = 0;
  std::string deviceId;
  bool payloadIsNull = true;
  std::string payloadText;
};

ChangeRow readOneBySeq(Database& db, int64_t seq) {
  auto stmt = db.prepare(
      "SELECT entity, entity_id, op, rev, updated_at, device_id, payload "
      "FROM change_log WHERE seq = ?");
  stmt.bindInt64(1, seq);
  REQUIRE(stmt.step());
  ChangeRow row;
  row.entity = stmt.columnText(0);
  row.entityId = stmt.columnText(1);
  row.op = stmt.columnText(2);
  row.rev = stmt.columnInt64(3);
  row.updatedAt = stmt.columnInt64(4);
  row.deviceId = stmt.columnText(5);
  row.payloadIsNull = stmt.columnIsNull(6);
  if (!row.payloadIsNull) row.payloadText = stmt.columnText(6);
  return row;
}

int64_t countChangeRows(Database& db) {
  auto stmt = db.prepare("SELECT COUNT(*) FROM change_log");
  REQUIRE(stmt.step());
  return stmt.columnInt64(0);
}

} // namespace

TEST_CASE("repo_changelog: append writes all fields and maps upsert to text", "[repo_changelog]") {
  Database db = freshDb();
  {
    auto txn = db.begin();
    append(db, "tracks", "t1", ChangeOp::kUpsert, 1, 1700000000, "dev-a");
    txn.commit();
  }

  auto row = readOneBySeq(db, 1);
  CHECK(row.entity == "tracks");
  CHECK(row.entityId == "t1");
  CHECK(row.op == "upsert");
  CHECK(row.rev == 1);
  CHECK(row.updatedAt == 1700000000);
  CHECK(row.deviceId == "dev-a");
  CHECK(row.payloadIsNull);
}

TEST_CASE("repo_changelog: kDelete maps to the literal delete", "[repo_changelog]") {
  Database db = freshDb();
  {
    auto txn = db.begin();
    append(db, "playlists", "p1", ChangeOp::kDelete, 2, 1700000001, "dev-a");
    txn.commit();
  }
  CHECK(readOneBySeq(db, 1).op == "delete");
}

TEST_CASE("repo_changelog: payload round-trips through JSON", "[repo_changelog]") {
  Database db = freshDb();
  Json payload = {{"title", "乱码修复测试"}, {"durationMs", 12345}};
  {
    auto txn = db.begin();
    append(db, "tracks", "t2", ChangeOp::kUpsert, 1, 1700000002, "dev-a", payload);
    txn.commit();
  }

  auto row = readOneBySeq(db, 1);
  REQUIRE_FALSE(row.payloadIsNull);
  CHECK(Json::parse(row.payloadText) == payload);
}

TEST_CASE("repo_changelog: append participates in the callers transaction, not its own", "[repo_changelog]") {
  Database db = freshDb();
  {
    auto txn = db.begin();
    db.prepare("INSERT INTO roots (id, path, enabled, added_at) VALUES ('r1', '/m', 1, 0)").step();
    append(db, "roots", "r1", ChangeOp::kUpsert, 1, 1700000003, "dev-a");
    // 故意不 commit：如果 append() 偷偷自己开/提交了事务，下面这一行
    // change_log 记录会在业务表回滚之后依然留下来，破坏"业务表与 change_log
    // 同生共死"的约定。
  }

  CHECK(countChangeRows(db) == 0);
  auto stmt = db.prepare("SELECT COUNT(*) FROM roots");
  REQUIRE(stmt.step());
  CHECK(stmt.columnInt64(0) == 0);
}

TEST_CASE("repo_changelog: seq increases in insertion order across multiple appends", "[repo_changelog]") {
  Database db = freshDb();
  {
    auto txn = db.begin();
    append(db, "tracks", "t1", ChangeOp::kUpsert, 1, 100, "dev-a");
    append(db, "tracks", "t2", ChangeOp::kUpsert, 1, 101, "dev-a");
    append(db, "tracks", "t1", ChangeOp::kDelete, 2, 102, "dev-a");
    txn.commit();
  }

  CHECK(readOneBySeq(db, 1).entityId == "t1");
  CHECK(readOneBySeq(db, 2).entityId == "t2");
  CHECK(readOneBySeq(db, 3).op == "delete");
}
