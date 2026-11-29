#include <catch2/catch_test_macros.hpp>

#include "db/migrations.h"
#include "db/repo_roots.h"
#include "db/repo_tracks.h"

using namespace yinxia::db;

namespace {

Database makeDb() {
  Database db = Database::open(":memory:");
  migrate(db);
  return db;
}

// 往某个根下插一首曲目，返回 track id。
std::string addTrack(Database& db, const std::string& rootId, const std::string& path) {
  ScanTrackInput in;
  in.rootId = rootId;
  in.path = path;
  in.title = path;
  in.size = 1;
  in.mtime = 1;
  return upsertFromScan(db, in, 1000, "dev");
}

int64_t countTracks(Database& db) {
  auto st = db.prepare("SELECT COUNT(*) FROM tracks");
  st.step();
  return st.columnInt64(0);
}

int64_t countChangeLog(Database& db) {
  auto st = db.prepare("SELECT COUNT(*) FROM change_log WHERE op = 'delete'");
  st.step();
  return st.columnInt64(0);
}

} // namespace

TEST_CASE("repo_roots: addRoot returns the existing id for a duplicate path", "[repo_roots]") {
  auto db = makeDb();
  auto txn = db.begin();
  auto id = addRoot(db, "/music", 100);
  CHECK(id.size() == 36);
  CHECK(addRoot(db, "/music", 200) == id); // 重复添加等价于什么都没发生
  CHECK(listRoots(db).size() == 1);
  CHECK_THROWS_AS(addRoot(db, "", 100), std::invalid_argument);
  txn.commit();
}

TEST_CASE("repo_roots: listRoots carries the live track count", "[repo_roots]") {
  auto db = makeDb();
  auto txn = db.begin();
  auto a = addRoot(db, "/a", 100);
  auto b = addRoot(db, "/b", 200);
  addTrack(db, a, "1.mp3");
  addTrack(db, a, "2.mp3");
  addTrack(db, b, "3.mp3");
  // 软删的曲目不该计入。
  softDeleteMissing(db, b, {}, 300, "dev");

  auto roots = listRoots(db);
  REQUIRE(roots.size() == 2);
  CHECK(roots[0].path == "/a"); // 按 added_at 升序
  CHECK(roots[0].trackCount == 2);
  CHECK(roots[1].path == "/b");
  CHECK(roots[1].trackCount == 0);
  CHECK(roots[0].enabled);
  txn.commit();
}

TEST_CASE("repo_roots: getRootById and getRootByPath agree", "[repo_roots]") {
  auto db = makeDb();
  auto txn = db.begin();
  auto id = addRoot(db, "/music", 100);
  auto byId = getRootById(db, id);
  auto byPath = getRootByPath(db, "/music");
  REQUIRE(byId.has_value());
  REQUIRE(byPath.has_value());
  CHECK(byId->path == "/music");
  CHECK(byPath->id == id);
  CHECK(byId->addedAt == 100);
  CHECK_FALSE(getRootById(db, "nope").has_value());
  CHECK_FALSE(getRootByPath(db, "/nope").has_value());
  txn.commit();
}

TEST_CASE("repo_roots: setRootEnabled toggles the flag", "[repo_roots]") {
  auto db = makeDb();
  auto txn = db.begin();
  auto id = addRoot(db, "/music", 100);
  setRootEnabled(db, id, false);
  CHECK_FALSE(getRootById(db, id)->enabled);
  setRootEnabled(db, id, true);
  CHECK(getRootById(db, id)->enabled);
  CHECK_THROWS_AS(setRootEnabled(db, "nope", true), std::runtime_error);
  txn.commit();
}

TEST_CASE("repo_roots: removeRoot with deleteTracks logs the deletions", "[repo_roots]") {
  auto db = makeDb();
  auto txn = db.begin();
  auto id = addRoot(db, "/music", 100);
  addTrack(db, id, "1.mp3");
  addTrack(db, id, "2.mp3");

  removeRoot(db, id, /*deleteTracks=*/true, 500, "dev");
  CHECK_FALSE(getRootById(db, id).has_value());
  CHECK(countTracks(db) == 0);     // 外键 cascade 带走了本机的行
  CHECK(countChangeLog(db) == 2);  // 但删除记录留在 change_log 里，可同步出去
  txn.commit();
}

TEST_CASE("repo_roots: removeRoot without deleteTracks logs nothing", "[repo_roots]") {
  auto db = makeDb();
  auto txn = db.begin();
  auto id = addRoot(db, "/music", 100);
  addTrack(db, id, "1.mp3");

  removeRoot(db, id, /*deleteTracks=*/false, 500, "dev");
  CHECK_FALSE(getRootById(db, id).has_value());
  CHECK(countTracks(db) == 0);    // 本机不再管理这个目录
  CHECK(countChangeLog(db) == 0); // 别的设备保留自己的副本
  txn.commit();
}

TEST_CASE("repo_roots: removeRoot rejects an unknown id", "[repo_roots]") {
  auto db = makeDb();
  auto txn = db.begin();
  CHECK_THROWS_AS(removeRoot(db, "nope", true, 500, "dev"), std::runtime_error);
  txn.commit();
}
