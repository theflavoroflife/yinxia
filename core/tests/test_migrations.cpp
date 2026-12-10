// 覆盖 core/src/db/migrations.h 的关键行为（design.md §5.2 "迁移"）：
//   1) 全新 :memory: 数据库 migrate() 到最新版本后，PRAGMA user_version
//      与建出的表都符合预期；
//   2) 重复调用 migrate() 是幂等的（不会报错，也不会丢数据）；
//   3) 传一个比当前版本更小的 targetVersion 时什么都不做（不降级）；
//   4) 数据库版本比本次编译内置的最新版本还新时拒绝迁移并抛异常
//      （模拟"被更新版本的程序打开过"的场景）。
//
// 注意：TEST_CASE 名字一律 ASCII（design.md §16.7 第 4 条踩坑记录）。
#include "db/migrations.h"

#include "db/connection.h"

#include <stdexcept>

#include <catch2/catch_test_macros.hpp>

using yinxia::db::currentSchemaVersion;
using yinxia::db::Database;
using yinxia::db::migrate;

namespace {

bool tableExists(Database& db, const char* name) {
  auto stmt = db.prepare("SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = ?");
  stmt.bindText(1, name);
  return stmt.step();
}

} // namespace

TEST_CASE("migrations: fresh database reaches latest version with expected tables", "[migrations]") {
  Database db = Database::open(":memory:");
  REQUIRE(currentSchemaVersion(db) == 0);

  migrate(db);

  CHECK(currentSchemaVersion(db) == 9);
  CHECK(tableExists(db, "meta"));
  CHECK(tableExists(db, "roots"));
  CHECK(tableExists(db, "tracks"));
  CHECK(tableExists(db, "playlists"));
  CHECK(tableExists(db, "playlist_items"));
  CHECK(tableExists(db, "favorites"));
  CHECK(tableExists(db, "play_history"));
  CHECK(tableExists(db, "play_state"));
  CHECK(tableExists(db, "sources"));
  CHECK(tableExists(db, "downloads"));
  CHECK(tableExists(db, "change_log"));
  CHECK(tableExists(db, "accounts"));
  CHECK(tableExists(db, "track_cache"));
  CHECK(tableExists(db, "sync_peers"));
  CHECK(tableExists(db, "sync_root_tombstones"));
  CHECK(tableExists(db, "now_playing"));
}

TEST_CASE("migrations: running migrate twice is idempotent", "[migrations]") {
  Database db = Database::open(":memory:");
  migrate(db);

  // 插入一行，确认第二次 migrate() 不会把表重建掉（如果 CREATE TABLE 真的被
  // 再跑一次，会直接在这里抛异常，测试会失败在这一步而不是后面的断言）。
  db.prepare("INSERT INTO roots (id, path, enabled, added_at) VALUES ('r1', '/music', 1, 0)")
      .step();

  REQUIRE_NOTHROW(migrate(db));

  auto stmt = db.prepare("SELECT COUNT(*) FROM roots");
  REQUIRE(stmt.step());
  CHECK(stmt.columnInt64(0) == 1);
}

TEST_CASE("migrations: smaller targetVersion than current is a no-op, not a downgrade", "[migrations]") {
  Database db = Database::open(":memory:");
  migrate(db); // -> 最新版本

  REQUIRE_NOTHROW(migrate(db, 0));
  CHECK(currentSchemaVersion(db) == 9); // 没有被降级
  CHECK(tableExists(db, "tracks"));     // 表还在
}

TEST_CASE("migrations: v7 with existing peers upgrades to v8 and keeps the rows", "[migrations]") {
  // 008 给 sync_peers 加 locations 列：老库里的设备行要留着，新列是「不知道」。
  Database db = Database::open(":memory:");
  migrate(db, 7);
  db.prepare("INSERT INTO sync_peers (device_id, name, platform, last_seq) VALUES ('dev-a', 'Studio', 'windows', 9)")
      .step();

  REQUIRE_NOTHROW(migrate(db));

  CHECK(currentSchemaVersion(db) == 9);
  auto st = db.prepare("SELECT name, platform, last_seq, locations FROM sync_peers WHERE device_id = 'dev-a'");
  REQUIRE(st.step());
  CHECK(st.columnText(0) == "Studio");
  CHECK(st.columnText(1) == "windows");
  CHECK(st.columnInt64(2) == 9);
  CHECK(st.columnText(3) == "[]");
}

TEST_CASE("migrations: v8 with existing rows upgrades to v9 and keeps them", "[migrations]") {
  // 009 只新建 now_playing（跨设备播放接力，design.md §21.2）：旧表里已有的行原样留着。
  Database db = Database::open(":memory:");
  migrate(db, 8);
  db.prepare("INSERT INTO sync_peers (device_id, name, platform, last_seq) VALUES ('dev-a', 'Studio', 'windows', 9)")
      .step();

  REQUIRE_NOTHROW(migrate(db));

  CHECK(currentSchemaVersion(db) == 9);
  CHECK(tableExists(db, "now_playing"));
  auto peers = db.prepare("SELECT name, last_seq FROM sync_peers WHERE device_id = 'dev-a'");
  REQUIRE(peers.step());
  CHECK(peers.columnText(0) == "Studio");
  CHECK(peers.columnInt64(1) == 9);
}

TEST_CASE("migrations: database newer than this build supports refuses to migrate", "[migrations]") {
  Database db = Database::open(":memory:");
  migrate(db); // -> version 1

  // 模拟"被更新版本的程序打开过"：把 user_version 直接改成一个本构建不
  // 认识的更高版本号。
  db.prepare("PRAGMA user_version = 999").step();

  CHECK_THROWS_AS(migrate(db), std::runtime_error);
  CHECK_THROWS_AS(migrate(db, 999), std::runtime_error);
}
