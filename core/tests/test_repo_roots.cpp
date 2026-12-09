#include <catch2/catch_test_macros.hpp>

#include "db/migrations.h"
#include "db/repo_downloads.h"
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

// 一个最小的下载任务，返回任务 id（state=queued，没有 file_path）。
std::string basicDownload(Database& db, const std::string& remoteId) {
  DownloadRequest req;
  req.sourceId = "source";
  req.remoteId = remoteId;
  req.title = "Song";
  req.artist = "Artist";
  req.album = "Album";
  req.url = "https://example.com/" + remoteId + ".mp3";
  req.format = "mp3";
  return enqueue(db, req, 1000);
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

// design.md §20.5：iOS 重装后 App 容器换目录名，启动时把库里的绝对路径搬过去。

TEST_CASE("repo_roots: rebasePaths moves local roots and download files under the old prefix",
          "[repo_roots][rebase]") {
  auto db = makeDb();
  auto txn = db.begin();
  const std::string oldHome = "/var/mobile/Containers/Data/Application/OLD";
  const std::string newHome = "/var/mobile/Containers/Data/Application/NEW";
  auto moved = addRoot(db, oldHome + "/Documents/Music/Albums", 100);
  auto untouched = addRoot(db, "/private/var/mobile/Media", 200);
  // 前缀长得像但不是同一个路径段：OLD2 不算在 OLD 之下。
  auto lookalike = addRoot(db, oldHome + "2/Documents/Music/x", 300);
  addTrack(db, moved, "1.mp3");
  addTrack(db, untouched, "2.mp3");
  addTrack(db, lookalike, "3.mp3");

  const auto inside = basicDownload(db, "a");
  setFilePath(db, inside, oldHome + "/Documents/Music/Yinxia/a.mp3", 401);
  const auto outside = basicDownload(db, "b");
  setFilePath(db, outside, "/private/var/mobile/Media/b.mp3", 401);
  const auto pending = basicDownload(db, "c");

  const auto counts = rebasePaths(db, oldHome, newHome, 1000);
  CHECK(counts.roots == 1);
  CHECK(counts.downloads == 1);
  CHECK(getRootById(db, moved)->path == newHome + "/Documents/Music/Albums");
  CHECK(getRootById(db, untouched)->path == "/private/var/mobile/Media");
  CHECK(getRootById(db, lookalike)->path == oldHome + "2/Documents/Music/x");
  // tracks.path 相对根，不用动；三首都还在。
  CHECK(countTracks(db) == 3);

  const auto movedDownload = getDownloadById(db, inside);
  REQUIRE(movedDownload.has_value());
  CHECK(movedDownload->filePath == newHome + "/Documents/Music/Yinxia/a.mp3");
  CHECK(movedDownload->updatedAt == 1000);
  CHECK(getDownloadById(db, outside)->filePath == "/private/var/mobile/Media/b.mp3");
  CHECK(getDownloadById(db, outside)->updatedAt == 401);
  CHECK_FALSE(getDownloadById(db, pending)->filePath.has_value());
  txn.commit();
}

TEST_CASE("repo_roots: rebasePaths keeps the existing root when the new path is taken",
          "[repo_roots][rebase]") {
  auto db = makeDb();
  auto txn = db.begin();
  const std::string oldHome = "/old";
  const std::string newHome = "/new";
  // 重装后、这个办法上线之前，用户把同一个文件夹又导入了一遍：新路径上已经有一行。
  auto stale = addRoot(db, oldHome + "/Music/x", 100);
  addTrack(db, stale, "1.mp3");
  auto fresh = addRoot(db, newHome + "/Music/x", 200);
  addTrack(db, fresh, "1.mp3");
  addTrack(db, fresh, "2.mp3");

  const auto counts = rebasePaths(db, oldHome, newHome, 300);
  CHECK(counts.roots == 1); // 处理过一行：撞上被删掉的那个
  CHECK(counts.downloads == 0);
  CHECK_FALSE(getRootById(db, stale).has_value());
  CHECK(getRootById(db, fresh)->path == newHome + "/Music/x");
  // 旧根的曲目随它一起没了，新根自己扫出来的还在。
  CHECK(countTracks(db) == 2);
  CHECK(countChangeLog(db) == 0); // 不写 change_log：本机的路径搬家，别的设备不关心
  txn.commit();
}

TEST_CASE("repo_roots: rebasePaths leaves remote roots alone", "[repo_roots][rebase]") {
  auto db = makeDb();
  auto txn = db.begin();
  auto local = addRoot(db, "/old/Music", 100);
  db.prepare("INSERT INTO roots (id, path, enabled, added_at, kind) VALUES ('webdav', '/old/Remote', 1, 2, 'webdav')")
      .step();

  const auto counts = rebasePaths(db, "/old", "/new", 300);
  CHECK(counts.roots == 1);
  CHECK(getRootById(db, local)->path == "/new/Music");
  CHECK(getRootById(db, "webdav")->path == "/old/Remote");
  txn.commit();
}

TEST_CASE("repo_roots: rebasePaths with empty or equal prefixes changes nothing", "[repo_roots][rebase]") {
  auto db = makeDb();
  auto txn = db.begin();
  auto id = addRoot(db, "/same/Music", 100);

  CHECK(rebasePaths(db, "", "/new", 300).roots == 0);
  CHECK(rebasePaths(db, "/same", "", 300).roots == 0);
  CHECK(rebasePaths(db, "/same", "/same", 300).roots == 0);
  CHECK(getRootById(db, id)->path == "/same/Music");
  txn.commit();
}
