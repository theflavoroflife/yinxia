// 覆盖 core/src/db/connection.h 的关键行为（design.md §14.2）：
//   1) open + prepare + bind + step 的基本增删改查路径；
//   2) Transaction 析构时若未 commit() 自动回滚（防止异常路径下半写）；
//   3) Transaction::commit() 后数据真正持久化；
//   4) PRAGMA foreign_keys=ON 确实生效（外键约束会拦下非法插入）。
//
// 用 ":memory:" 而不是磁盘文件：避免测试之间互相污染，也不需要清理临时文件。
// 注意：TEST_CASE 名字一律 ASCII（design.md §16.7 第 4 条踩坑记录）。
#include "db/connection.h"

#include <stdexcept>
#include <string>

#include <catch2/catch_test_macros.hpp>

using yinxia::db::Database;

TEST_CASE("connection: open, create table, insert and query roundtrip", "[connection]") {
  Database db = Database::open(":memory:");

  {
    auto stmt = db.prepare("CREATE TABLE t (id INTEGER PRIMARY KEY, name TEXT)");
    REQUIRE_FALSE(stmt.step());
  }
  {
    auto stmt = db.prepare("INSERT INTO t (id, name) VALUES (?, ?)");
    stmt.bindInt64(1, 1);
    stmt.bindText(2, "hello");
    REQUIRE_FALSE(stmt.step());
  }
  {
    auto stmt = db.prepare("SELECT name FROM t WHERE id = ?");
    stmt.bindInt64(1, 1);
    REQUIRE(stmt.step());
    CHECK(stmt.columnText(0) == "hello");
    REQUIRE_FALSE(stmt.step());
  }
}

TEST_CASE("connection: bindNull round-trips to a NULL column", "[connection]") {
  Database db = Database::open(":memory:");
  db.prepare("CREATE TABLE t (id INTEGER PRIMARY KEY, name TEXT)").step();

  {
    auto stmt = db.prepare("INSERT INTO t (id, name) VALUES (?, ?)");
    stmt.bindInt64(1, 1);
    stmt.bindNull(2);
    REQUIRE_FALSE(stmt.step());
  }
  {
    auto stmt = db.prepare("SELECT name FROM t WHERE id = ?");
    stmt.bindInt64(1, 1);
    REQUIRE(stmt.step());
    CHECK(stmt.columnIsNull(0));
  }
}

TEST_CASE("connection: dropping a Transaction without commit rolls back", "[connection]") {
  Database db = Database::open(":memory:");
  db.prepare("CREATE TABLE t (id INTEGER PRIMARY KEY)").step();

  {
    auto txn = db.begin();
    auto stmt = db.prepare("INSERT INTO t (id) VALUES (1)");
    stmt.step();
    // 故意不调用 txn.commit()，走到作用域结束触发析构 -> 自动 ROLLBACK。
  }

  auto stmt = db.prepare("SELECT COUNT(*) FROM t");
  REQUIRE(stmt.step());
  CHECK(stmt.columnInt64(0) == 0);
}

TEST_CASE("connection: Transaction::commit persists the write", "[connection]") {
  Database db = Database::open(":memory:");
  db.prepare("CREATE TABLE t (id INTEGER PRIMARY KEY)").step();

  {
    auto txn = db.begin();
    auto stmt = db.prepare("INSERT INTO t (id) VALUES (1)");
    stmt.step();
    txn.commit();
  }

  auto stmt = db.prepare("SELECT COUNT(*) FROM t");
  REQUIRE(stmt.step());
  CHECK(stmt.columnInt64(0) == 1);
}

TEST_CASE("connection: foreign_keys pragma is enforced", "[connection]") {
  Database db = Database::open(":memory:");
  db.prepare("CREATE TABLE parent (id INTEGER PRIMARY KEY)").step();
  db.prepare(
        "CREATE TABLE child (id INTEGER PRIMARY KEY, "
        "parent_id INTEGER REFERENCES parent(id))")
      .step();

  // 插入一个指向不存在的 parent 的 child：若 PRAGMA foreign_keys=ON 真的生效，
  // step() 应该抛异常（connection.cpp 把 sqlite 错误码转成了 std::runtime_error）。
  auto stmt = db.prepare("INSERT INTO child (id, parent_id) VALUES (1, 999)");
  CHECK_THROWS_AS(stmt.step(), std::runtime_error);
}
