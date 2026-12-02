// 覆盖 core/src/db/repo_downloads.h：
//   1) toString / parseDownloadState 六个状态往返，未知字符串抛 invalid_argument；
//   2) enqueue 插入新任务，初始 state=queued、bytes_done=0；
//   3) 重复 enqueue 同一 (source_id, remote_id)：非 done 的旧任务被重置并换上新 url；
//   4) 重复 enqueue 一个已 done 的任务：原样返回旧 id，字段纹丝不动；
//   5) updateProgress 更新进度；bytesTotal 传 nullopt 时保持原值不变；
//   6) setState 写入状态与 error_code，传 nullopt 会清空 error_code；
//   7) 三个写操作对未知 id 都抛 std::runtime_error；
//   8) setFilePath 记录落盘路径；
//   9) findByRemote 命中/未命中；
//  10) listDownloads 的状态过滤、倒序与分页；
//  11) removeDownload 物理删除，对不存在的 id 是 no-op；
//  12) 下载任务不往 change_log 写（§14.2 的例外，本轮确认的设计）。
//
// 注意：TEST_CASE 名字一律 ASCII（design.md §16.7 第 4 条踩坑记录）。
#include "db/repo_downloads.h"

#include "db/connection.h"
#include "db/migrations.h"

#include <stdexcept>
#include <string>

#include <catch2/catch_test_macros.hpp>

using yinxia::db::Database;
using yinxia::db::DownloadRequest;
using yinxia::db::DownloadState;
using yinxia::db::enqueue;
using yinxia::db::findByRemote;
using yinxia::db::getDownloadById;
using yinxia::db::listDownloads;
using yinxia::db::listDownloadsByAlbum;
using yinxia::db::listOldestQueued;
using yinxia::db::migrate;
using yinxia::db::parseDownloadState;
using yinxia::db::removeDownload;
using yinxia::db::setFilePath;
using yinxia::db::setState;
using yinxia::db::toString;
using yinxia::db::updateProgress;

namespace {

Database freshDb() {
  Database db = Database::open(":memory:");
  migrate(db);
  return db;
}

DownloadRequest basicRequest(std::string sourceId, std::string remoteId, std::string url) {
  DownloadRequest req;
  req.sourceId = std::move(sourceId);
  req.remoteId = std::move(remoteId);
  req.title = "Song";
  req.artist = "Artist";
  req.album = "Album";
  req.url = std::move(url);
  req.format = "mp3";
  return req;
}

int64_t countChangeRows(Database& db) {
  auto stmt = db.prepare("SELECT COUNT(*) FROM change_log");
  REQUIRE(stmt.step());
  return stmt.columnInt64(0);
}

} // namespace

TEST_CASE("the worker query starts at the oldest queued download", "[db][downloads]") {
  auto db = freshDb();
  enqueue(db, basicRequest("source", "newest", "http://x/new"), 30);
  const auto oldest = enqueue(db, basicRequest("source", "oldest", "http://x/old"), 10);
  const auto running = enqueue(db, basicRequest("source", "running", "http://x/run"), 5);
  setState(db, running, DownloadState::kRunning, std::nullopt, 40);

  const auto first = listOldestQueued(db, 1);
  REQUIRE(first.size() == 1);
  CHECK(first[0].id == oldest);
}

TEST_CASE("repo_downloads: download state round-trips through text", "[repo_downloads]") {
  const DownloadState all[] = {DownloadState::kQueued,  DownloadState::kRunning,
                                DownloadState::kPaused,  DownloadState::kDone,
                                DownloadState::kFailed,  DownloadState::kCancelled};
  for (auto s : all) {
    CHECK(parseDownloadState(toString(s)) == s);
  }
  CHECK(toString(DownloadState::kCancelled) == "cancelled");
  CHECK_THROWS_AS(parseDownloadState("not-a-state"), std::invalid_argument);
}

TEST_CASE("repo_downloads: enqueue inserts a queued task", "[repo_downloads]") {
  Database db = freshDb();
  std::string id;
  {
    auto txn = db.begin();
    auto req = basicRequest("jamendo", "r1", "https://example.test/a.mp3");
    req.bytesTotal = 1024;
    req.license = std::string("CC-BY");
    id = enqueue(db, req, 1000);
    txn.commit();
  }

  auto row = getDownloadById(db, id);
  REQUIRE(row.has_value());
  CHECK(row->sourceId == "jamendo");
  CHECK(row->remoteId == "r1");
  CHECK(row->state == DownloadState::kQueued);
  CHECK(row->bytesDone == 0);
  CHECK(row->bytesTotal == 1024);
  CHECK(row->license == "CC-BY");
  CHECK_FALSE(row->errorCode.has_value());
  CHECK_FALSE(row->filePath.has_value());
  CHECK(row->createdAt == 1000);
  CHECK(row->updatedAt == 1000);
  CHECK(countChangeRows(db) == 0); // 下载任务不进同步流水
}

TEST_CASE("repo_downloads: re-enqueueing an unfinished task resets it and refreshes the url", "[repo_downloads]") {
  Database db = freshDb();
  std::string id;
  {
    auto txn = db.begin();
    id = enqueue(db, basicRequest("jamendo", "r1", "https://example.test/old.mp3"), 1000);
    updateProgress(db, id, 512, 1024, 1500);
    setState(db, id, DownloadState::kFailed, std::string_view("E_NET"), 1600);
    txn.commit();
  }

  std::string id2;
  {
    auto txn = db.begin();
    id2 = enqueue(db, basicRequest("jamendo", "r1", "https://example.test/new.mp3"), 2000);
    txn.commit();
  }
  CHECK(id2 == id);

  auto row = getDownloadById(db, id);
  REQUIRE(row.has_value());
  CHECK(row->state == DownloadState::kQueued);
  CHECK(row->bytesDone == 0);
  CHECK_FALSE(row->errorCode.has_value());
  CHECK(row->url == "https://example.test/new.mp3");
  CHECK(row->createdAt == 1000); // 复用旧行，入队时间不变
  CHECK(row->updatedAt == 2000);
}

TEST_CASE("repo_downloads: re-enqueueing a finished task leaves it untouched", "[repo_downloads]") {
  Database db = freshDb();
  std::string id;
  {
    auto txn = db.begin();
    id = enqueue(db, basicRequest("jamendo", "r1", "https://example.test/a.mp3"), 1000);
    updateProgress(db, id, 1024, 1024, 1500);
    setState(db, id, DownloadState::kDone, std::nullopt, 1600);
    setFilePath(db, id, "/music/a.mp3", 1600);
    txn.commit();
  }

  {
    auto txn = db.begin();
    CHECK(enqueue(db, basicRequest("jamendo", "r1", "https://example.test/other.mp3"), 2000) == id);
    txn.commit();
  }

  auto row = getDownloadById(db, id);
  REQUIRE(row.has_value());
  CHECK(row->state == DownloadState::kDone);
  CHECK(row->bytesDone == 1024);
  CHECK(row->url == "https://example.test/a.mp3"); // 没被新 url 覆盖
  CHECK(row->filePath == "/music/a.mp3");
  CHECK(row->updatedAt == 1600);
}

TEST_CASE("repo_downloads: updateProgress keeps bytes_total when none is given", "[repo_downloads]") {
  Database db = freshDb();
  std::string id;
  {
    auto txn = db.begin();
    id = enqueue(db, basicRequest("jamendo", "r1", "https://example.test/a.mp3"), 1000);
    updateProgress(db, id, 100, 2048, 1100);
    updateProgress(db, id, 300, std::nullopt, 1200);
    txn.commit();
  }

  auto row = getDownloadById(db, id);
  REQUIRE(row.has_value());
  CHECK(row->bytesDone == 300);
  CHECK(row->bytesTotal == 2048);
  CHECK(row->updatedAt == 1200);
}

TEST_CASE("repo_downloads: setState writes the error code and can clear it", "[repo_downloads]") {
  Database db = freshDb();
  std::string id;
  {
    auto txn = db.begin();
    id = enqueue(db, basicRequest("jamendo", "r1", "https://example.test/a.mp3"), 1000);
    setState(db, id, DownloadState::kFailed, std::string_view("E_DISK_FULL"), 1100);
    txn.commit();
  }
  CHECK(getDownloadById(db, id)->errorCode == "E_DISK_FULL");

  {
    auto txn = db.begin();
    setState(db, id, DownloadState::kRunning, std::nullopt, 1200);
    txn.commit();
  }
  auto row = getDownloadById(db, id);
  CHECK(row->state == DownloadState::kRunning);
  CHECK_FALSE(row->errorCode.has_value());
}

TEST_CASE("repo_downloads: writes against an unknown id throw", "[repo_downloads]") {
  Database db = freshDb();
  auto txn = db.begin();
  CHECK_THROWS_AS(updateProgress(db, "nope", 1, std::nullopt, 1000), std::runtime_error);
  CHECK_THROWS_AS(setState(db, "nope", DownloadState::kDone, std::nullopt, 1000), std::runtime_error);
  CHECK_THROWS_AS(setFilePath(db, "nope", "/x.mp3", 1000), std::runtime_error);
}

TEST_CASE("repo_downloads: findByRemote locates an existing task", "[repo_downloads]") {
  Database db = freshDb();
  std::string id;
  {
    auto txn = db.begin();
    id = enqueue(db, basicRequest("jamendo", "r1", "https://example.test/a.mp3"), 1000);
    txn.commit();
  }
  auto found = findByRemote(db, "jamendo", "r1");
  REQUIRE(found.has_value());
  CHECK(found->id == id);
  CHECK_FALSE(findByRemote(db, "jamendo", "missing").has_value());
  CHECK_FALSE(getDownloadById(db, "missing").has_value());
}

TEST_CASE("repo_downloads: listDownloads filters by state and is newest-first", "[repo_downloads]") {
  Database db = freshDb();
  std::string a, b, c;
  {
    auto txn = db.begin();
    a = enqueue(db, basicRequest("s", "a", "https://example.test/a.mp3"), 1000);
    b = enqueue(db, basicRequest("s", "b", "https://example.test/b.mp3"), 3000);
    c = enqueue(db, basicRequest("s", "c", "https://example.test/c.mp3"), 2000);
    setState(db, c, DownloadState::kDone, std::nullopt, 2500);
    txn.commit();
  }

  auto all = listDownloads(db, std::nullopt, 0, 10);
  REQUIRE(all.size() == 3);
  CHECK(all[0].id == b); // created_at 3000
  CHECK(all[1].id == c); // 2000
  CHECK(all[2].id == a); // 1000

  auto queued = listDownloads(db, DownloadState::kQueued, 0, 10);
  REQUIRE(queued.size() == 2);
  CHECK(queued[0].id == b);
  CHECK(queued[1].id == a);

  auto page = listDownloads(db, std::nullopt, 1, 1);
  REQUIRE(page.size() == 1);
  CHECK(page[0].id == c);
}

TEST_CASE("repo_downloads: removeDownload deletes the row and tolerates unknown ids", "[repo_downloads]") {
  Database db = freshDb();
  std::string id;
  {
    auto txn = db.begin();
    id = enqueue(db, basicRequest("jamendo", "r1", "https://example.test/a.mp3"), 1000);
    txn.commit();
  }
  {
    auto txn = db.begin();
    removeDownload(db, id);
    removeDownload(db, "never-existed"); // 不存在也不抛
    txn.commit();
  }
  CHECK_FALSE(getDownloadById(db, id).has_value());
  CHECK(listDownloads(db, std::nullopt, 0, 10).empty());
}

TEST_CASE("repo_downloads: listDownloadsByAlbum matches raw artist and album", "[repo_downloads]") {
  // removeAlbum（§7.2「按专辑删除」）的匹配层：键是表里的原始字符串——
  // 艺术家相同专辑不同、专辑相同艺术家不同都**不**是同一组；空串是合法键
  // （「未知艺术家/未知专辑」那一组），和"没给"是两回事。
  Database db = freshDb();
  std::string a, b, c, d;
  {
    auto txn = db.begin();
    auto req = basicRequest("s", "x", "https://example.test/x.mp3");
    req.artist = "甲";
    req.album = "同名专辑";
    a = enqueue(db, req, 1000);
    req.remoteId = "y";
    req.url = "https://example.test/y.mp3";
    b = enqueue(db, req, 2000);
    req.artist = "乙";
    req.album = "同名专辑";
    req.remoteId = "z";
    req.url = "https://example.test/z.mp3";
    c = enqueue(db, req, 3000);
    req.artist = "甲";
    req.album = "另一张";
    req.remoteId = "w";
    req.url = "https://example.test/w.mp3";
    d = enqueue(db, req, 4000);
    txn.commit();
  }

  auto group = listDownloadsByAlbum(db, "甲", "同名专辑");
  REQUIRE(group.size() == 2);
  CHECK(group[0].id == b); // 组内同样 created_at 倒序
  CHECK(group[1].id == a);

  CHECK(listDownloadsByAlbum(db, "乙", "同名专辑").size() == 1); // 只看专辑不够
  CHECK(listDownloadsByAlbum(db, "甲", "另一张").size() == 1);
  CHECK(listDownloadsByAlbum(db, "没有", "没有").empty());      // 没匹配是空表，不抛

  // 空串键：入库时 artist/album 没给就是空串，落盘规则才用「未知艺术家/
  // 未知专辑」兜底（那不改列）。这一组能被精确选中。
  std::string blank;
  {
    auto txn = db.begin();
    auto req = basicRequest("s", "blank", "https://example.test/b.mp3");
    req.artist = "";
    req.album = "";
    blank = enqueue(db, req, 5000);
    txn.commit();
  }
  auto blankGroup = listDownloadsByAlbum(db, "", "");
  REQUIRE(blankGroup.size() == 1);
  CHECK(blankGroup[0].id == blank);
}
