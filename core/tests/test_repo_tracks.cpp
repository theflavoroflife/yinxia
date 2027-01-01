// 覆盖 core/src/db/repo_tracks.h（design.md §14.2）：
//   1) upsertFromScan 在全新 (rootId, path) 上插入新行，rev=0，added_at=updated_at；
//   2) 同一 (rootId, path) 再次 upsert 复用 id、rev+1、added_at 不变；
//   3) upsertFromScan 能把一行软删的 track "复活"（deleted_at 清回 NULL）；
//   4) softDeleteMissing 只标记这次扫描没见到的 path，不动看见过的；
//   5) softDeleteBySource 只墓碑带 (source_id, remote_id) 的活行（下载入库
//      的逆操作，§7.2「按专辑删除」用），已经是墓碑的幂等跳过；
//   6) getById 查得到/查不到分别返回值/nullopt；
//   7) queryPage 的 rootId 过滤、墓碑排除在外都符合预期；
//   8) queryPage 的 search 能匹配 title/artist/album；
//   9) queryPage 的排序与分页正确；
//   另外每条用例都顺带验证 upsertFromScan/softDeleteMissing 会往 change_log 追加行。
//
// 注意：TEST_CASE 名字一律 ASCII（design.md §16.7 第 4 条踩坑记录）。
#include "db/repo_tracks.h"
#include "db/track_identity.h"

#include "db/connection.h"
#include "db/migrations.h"

#include <algorithm>
#include <string>
#include <vector>

#include <catch2/catch_test_macros.hpp>

using yinxia::db::Database;
using yinxia::db::getById;
using yinxia::db::alternates;
using yinxia::db::backfillGroupKeys;
using yinxia::db::groupKeyOf;
using yinxia::db::migrate;
using yinxia::db::queryPage;
using yinxia::db::ScanTrackInput;
using yinxia::db::softDeleteBySource;
using yinxia::db::softDeleteMissing;
using yinxia::db::TrackFilter;
using yinxia::db::TrackSort;
using yinxia::db::TrackSortField;
using yinxia::db::upsertFromScan;

namespace {

Database freshDb() {
  Database db = Database::open(":memory:");
  migrate(db);
  return db;
}

ScanTrackInput basicInput(std::string rootId, std::string path, std::string title) {
  ScanTrackInput in;
  in.rootId = std::move(rootId);
  in.path = std::move(path);
  in.title = std::move(title);
  in.artist = "Artist";
  in.album = "Album";
  in.albumArtist = "Artist";
  in.durationMs = 180000;
  in.size = 4096;
  in.mtime = 1000;
  return in;
}

int64_t countChangeRowsFor(Database& db, const std::string& entityId) {
  auto stmt = db.prepare("SELECT COUNT(*) FROM change_log WHERE entity = 'tracks' AND entity_id = ?");
  stmt.bindText(1, entityId);
  REQUIRE(stmt.step());
  return stmt.columnInt64(0);
}

} // namespace

TEST_CASE("repo_tracks: upsertFromScan inserts a brand new row", "[repo_tracks]") {
  Database db = freshDb();
  db.prepare("INSERT INTO roots (id, path, enabled, added_at) VALUES ('r1', '/m', 1, 0)").step();

  auto in = basicInput("r1", "a.mp3", "Song A");
  std::string id;
  {
    auto txn = db.begin();
    id = upsertFromScan(db, in, 1700000000, "dev-a");
    txn.commit();
  }

  auto row = getById(db, id);
  REQUIRE(row.has_value());
  CHECK(row->rootId == "r1");
  CHECK(row->path == "a.mp3");
  CHECK(row->title == "Song A");
  CHECK(row->rev == 0);
  CHECK(row->addedAt == 1700000000);
  CHECK(row->updatedAt == 1700000000);
  CHECK(row->deviceId == "dev-a");
  CHECK_FALSE(row->deletedAt.has_value());
  CHECK(countChangeRowsFor(db, id) == 1);
}

TEST_CASE("repo_tracks: upsertFromScan on the same path reuses id and bumps rev", "[repo_tracks]") {
  Database db = freshDb();
  db.prepare("INSERT INTO roots (id, path, enabled, added_at) VALUES ('r1', '/m', 1, 0)").step();

  std::string id;
  {
    auto txn = db.begin();
    id = upsertFromScan(db, basicInput("r1", "a.mp3", "Song A"), 1000, "dev-a");
    txn.commit();
  }
  {
    auto txn = db.begin();
    auto second = basicInput("r1", "a.mp3", "Song A (retagged)");
    second.mtime = 2000;
    std::string id2 = upsertFromScan(db, second, 2000, "dev-a");
    CHECK(id2 == id);
    txn.commit();
  }

  auto row = getById(db, id);
  REQUIRE(row.has_value());
  CHECK(row->title == "Song A (retagged)");
  CHECK(row->rev == 1);
  CHECK(row->addedAt == 1000);
  CHECK(row->updatedAt == 2000);
  CHECK(row->mtime == 2000);
  CHECK(countChangeRowsFor(db, id) == 2);
}

TEST_CASE("repo_tracks: a rescan keeps the source a download recorded", "[repo_tracks]") {
  // 扫描器不知道来源，给的 sourceId/remoteId 永远是空。下载来的文件改了
  // 标签再扫一遍，不能把"来自哪个曲源"冲掉——removeAlbum 靠它打墓碑。
  Database db = freshDb();
  db.prepare("INSERT INTO roots (id, path, enabled, added_at) VALUES ('r1', '/m', 1, 0)").step();

  auto downloaded = basicInput("r1", "a.mp3", "Song A");
  downloaded.sourceId = "jamendo";
  downloaded.remoteId = "42";
  const auto id = upsertFromScan(db, downloaded, 1000, "dev-a");

  auto rescanned = basicInput("r1", "a.mp3", "Song A (retagged)");
  rescanned.mtime = 2000;
  upsertFromScan(db, rescanned, 2000, "dev-a");

  auto row = getById(db, id);
  REQUIRE(row.has_value());
  CHECK(row->title == "Song A (retagged)");
  CHECK(row->sourceId == "jamendo");
  CHECK(row->remoteId == "42");
}

TEST_CASE("repo_tracks: pages over equal sort keys neither repeat nor skip rows",
          "[repo_tracks]") {
  // 排序键全相同（同一张专辑），翻页必须靠 id 兜底才稳定。
  Database db = freshDb();
  db.prepare("INSERT INTO roots (id, path, enabled, added_at) VALUES ('r1', '/m', 1, 0)").step();
  for (int i = 0; i < 25; ++i) {
    upsertFromScan(db, basicInput("r1", "t" + std::to_string(i) + ".mp3", "Same"), 1000, "d");
  }
  std::vector<std::string> seen;
  for (int64_t offset = 0; offset < 25; offset += 7) {
    auto page = queryPage(db, TrackFilter{}, TrackSort{TrackSortField::kAlbum, false}, offset, 7);
    for (const auto& t : page.items) seen.push_back(t.id);
  }
  REQUIRE(seen.size() == 25);
  std::sort(seen.begin(), seen.end());
  CHECK(std::adjacent_find(seen.begin(), seen.end()) == seen.end());
}

TEST_CASE("repo_tracks: upsertFromScan revives a soft-deleted row", "[repo_tracks]") {
  Database db = freshDb();
  db.prepare("INSERT INTO roots (id, path, enabled, added_at) VALUES ('r1', '/m', 1, 0)").step();

  std::string id;
  {
    auto txn = db.begin();
    id = upsertFromScan(db, basicInput("r1", "a.mp3", "Song A"), 1000, "dev-a");
    txn.commit();
  }
  {
    auto txn = db.begin();
    auto deleted = softDeleteMissing(db, "r1", {}, 2000, "dev-a");
    REQUIRE(deleted.size() == 1);
    CHECK(deleted[0] == id);
    txn.commit();
  }
  REQUIRE(getById(db, id)->deletedAt.has_value());

  {
    auto txn = db.begin();
    std::string id2 = upsertFromScan(db, basicInput("r1", "a.mp3", "Song A"), 3000, "dev-a");
    CHECK(id2 == id);
    txn.commit();
  }

  auto row = getById(db, id);
  REQUIRE(row.has_value());
  CHECK_FALSE(row->deletedAt.has_value());
  CHECK(row->rev == 2); // 0 insert -> 1 soft-delete -> 2 revive
}

TEST_CASE("repo_tracks: softDeleteMissing only marks paths absent from this scan", "[repo_tracks]") {
  Database db = freshDb();
  db.prepare("INSERT INTO roots (id, path, enabled, added_at) VALUES ('r1', '/m', 1, 0)").step();

  std::string idA, idB;
  {
    auto txn = db.begin();
    idA = upsertFromScan(db, basicInput("r1", "a.mp3", "A"), 1000, "dev-a");
    idB = upsertFromScan(db, basicInput("r1", "b.mp3", "B"), 1000, "dev-a");
    txn.commit();
  }

  std::vector<std::string> deleted;
  {
    auto txn = db.begin();
    deleted = softDeleteMissing(db, "r1", {"a.mp3"}, 2000, "dev-a");
    txn.commit();
  }

  REQUIRE(deleted.size() == 1);
  CHECK(deleted[0] == idB);
  CHECK_FALSE(getById(db, idA)->deletedAt.has_value());
  REQUIRE(getById(db, idB)->deletedAt.has_value());
  CHECK(*getById(db, idB)->deletedAt == 2000);
  CHECK(countChangeRowsFor(db, idB) == 2); // insert + soft-delete
}

TEST_CASE("repo_tracks: getById returns nullopt for an unknown id", "[repo_tracks]") {
  Database db = freshDb();
  CHECK_FALSE(getById(db, "does-not-exist").has_value());
}

TEST_CASE("repo_tracks: softDeleteBySource tombstones only live download-imported rows",
          "[repo_tracks]") {
  // removeAlbum（§7.2「按专辑删除」）的库那一半：按 (source_id, remote_id)
  // 精确打墓碑——用户自己扫描进来的行 source_id 是 NULL，不在打击范围里；
  // 已经是墓碑的不再重复处理（幂等，rev 不白涨）。
  Database db = freshDb();
  db.prepare("INSERT INTO roots (id, path, enabled, added_at) VALUES ('r1', '/m', 1, 0)").step();

  std::string downloaded, userFile;
  {
    auto txn = db.begin();
    auto in = basicInput("r1", "dl.mp3", "下载来的");
    in.sourceId = "jamendo";
    in.remoteId = "r-42";
    downloaded = upsertFromScan(db, in, 1000, "dev-a");
    userFile = upsertFromScan(db, basicInput("r1", "own.mp3", "自己的文件"), 1000, "dev-a");
    txn.commit();
  }

  std::vector<std::string> deleted;
  {
    auto txn = db.begin();
    deleted = softDeleteBySource(db, "jamendo", "r-42", 2000, "dev-a");
    txn.commit();
  }
  REQUIRE(deleted.size() == 1);
  CHECK(deleted[0] == downloaded);
  REQUIRE(getById(db, downloaded)->deletedAt.has_value());
  CHECK(*getById(db, downloaded)->deletedAt == 2000);
  CHECK(countChangeRowsFor(db, downloaded) == 2); // insert + delete 墓碑
  CHECK_FALSE(getById(db, userFile)->deletedAt.has_value()); // 不误伤

  // 没有匹配（别的曲源 / 已经是墓碑）返回空表；再删一次也不动 rev。
  {
    auto txn = db.begin();
    CHECK(softDeleteBySource(db, "jamendo", "别的", 3000, "dev-a").empty());
    CHECK(softDeleteBySource(db, "别的源", "r-42", 3000, "dev-a").empty());
    CHECK(softDeleteBySource(db, "jamendo", "r-42", 3000, "dev-a").empty());
    txn.commit();
  }
  CHECK(getById(db, downloaded)->rev == 1); // 只涨过一次（insert 是 0）

  // 重新下载落同一路径：upsertFromScan 撤销墓碑（文件复现，§6.1）。
  {
    auto txn = db.begin();
    auto again = basicInput("r1", "dl.mp3", "又下了一遍");
    again.sourceId = "jamendo";
    again.remoteId = "r-42";
    CHECK(upsertFromScan(db, again, 4000, "dev-a") == downloaded);
    txn.commit();
  }
  CHECK_FALSE(getById(db, downloaded)->deletedAt.has_value());
}

TEST_CASE("repo_tracks: queryPage filters by rootId and excludes soft-deleted tracks", "[repo_tracks]") {
  Database db = freshDb();
  db.prepare("INSERT INTO roots (id, path, enabled, added_at) VALUES ('r1', '/m1', 1, 0)").step();
  db.prepare("INSERT INTO roots (id, path, enabled, added_at) VALUES ('r2', '/m2', 1, 0)").step();

  {
    auto txn = db.begin();
    upsertFromScan(db, basicInput("r1", "a.mp3", "A"), 1000, "dev-a");
    upsertFromScan(db, basicInput("r1", "b.mp3", "B"), 1001, "dev-a");
    upsertFromScan(db, basicInput("r2", "c.mp3", "C"), 1002, "dev-a");
    txn.commit();
  }
  {
    auto txn = db.begin();
    softDeleteMissing(db, "r1", {"a.mp3"}, 2000, "dev-a"); // 删掉 b.mp3 对应的那行
    txn.commit();
  }

  TrackFilter filter;
  filter.rootId = std::string("r1");
  auto page = queryPage(db, filter, TrackSort{}, 0, 50);
  REQUIRE(page.total == 1);
  REQUIRE(page.items.size() == 1);
  CHECK(page.items[0].title == "A");
}

TEST_CASE("repo_tracks: queryPage search matches title, artist or album", "[repo_tracks]") {
  Database db = freshDb();
  db.prepare("INSERT INTO roots (id, path, enabled, added_at) VALUES ('r1', '/m', 1, 0)").step();

  {
    auto txn = db.begin();
    auto a = basicInput("r1", "a.mp3", "Morning Light");
    auto b = basicInput("r1", "b.mp3", "Evening Song");
    b.artist = "Morning Band";
    auto c = basicInput("r1", "c.mp3", "Night Tune");
    upsertFromScan(db, a, 1000, "dev-a");
    upsertFromScan(db, b, 1001, "dev-a");
    upsertFromScan(db, c, 1002, "dev-a");
    txn.commit();
  }

  TrackFilter filter;
  filter.search = std::string("Morning");
  auto page = queryPage(db, filter, TrackSort{}, 0, 50);
  CHECK(page.total == 2);
}

TEST_CASE("repo_tracks: queryPage sorts and paginates", "[repo_tracks]") {
  Database db = freshDb();
  db.prepare("INSERT INTO roots (id, path, enabled, added_at) VALUES ('r1', '/m', 1, 0)").step();

  {
    auto txn = db.begin();
    upsertFromScan(db, basicInput("r1", "a.mp3", "Charlie"), 1000, "dev-a");
    upsertFromScan(db, basicInput("r1", "b.mp3", "Alpha"), 1001, "dev-a");
    upsertFromScan(db, basicInput("r1", "c.mp3", "Bravo"), 1002, "dev-a");
    txn.commit();
  }

  TrackSort byTitleAsc;
  byTitleAsc.field = TrackSortField::kTitle;
  byTitleAsc.descending = false;

  auto page = queryPage(db, TrackFilter{}, byTitleAsc, 0, 2);
  REQUIRE(page.total == 3);
  REQUIRE(page.items.size() == 2);
  CHECK(page.items[0].title == "Alpha");
  CHECK(page.items[1].title == "Bravo");

  auto page2 = queryPage(db, TrackFilter{}, byTitleAsc, 2, 2);
  REQUIRE(page2.items.size() == 1);
  CHECK(page2.items[0].title == "Charlie");
}

TEST_CASE("track groups normalize metadata and prefer a cached alternate", "[repo_tracks]") {
  CHECK(groupKeyOf(std::nullopt, std::nullopt, std::nullopt,
                   "Artist", "Other", "Album", "Song", 180000) ==
        "fp:artist|album|song|60");
  CHECK(groupKeyOf(std::nullopt, std::nullopt, std::nullopt,
                   "", "Ａｒｔｉｓｔ", " Album  Name ", "Song", 180000) ==
        "fp:artist|album name|song|60");
  CHECK(groupKeyOf("jamendo", "123", std::nullopt,
                   "A", "A", "B", "C", 1000) == "src:jamendo:123");

  auto db = freshDb();
  db.prepare("INSERT INTO roots(id,path,enabled,added_at,kind,priority) "
             "VALUES('local','C:/music',1,0,'local',10),"
             "('remote','webdav+https://host/music',1,0,'webdav',20)").step();
  auto local = basicInput("local", "song.mp3", "Same Song");
  auto remote = basicInput("remote", "song.mp3", "Same Song");
  std::string localId, remoteId;
  {
    auto tx = db.begin();
    localId = upsertFromScan(db, local, 1, "device");
    remoteId = upsertFromScan(db, remote, 2, "device");
    tx.commit();
  }
  auto page = queryPage(db, TrackFilter{.dedupe = true}, TrackSort{}, 0, 10);
  REQUIRE(page.total == 1);
  CHECK(page.items.front().id == localId);
  auto choices = alternates(db, remoteId);
  REQUIRE(choices.size() == 2);
  CHECK(choices[0].id == localId);
  CHECK(choices[1].id == remoteId);

  auto cache = db.prepare(
      "INSERT INTO track_cache(track_id,file,size,src_mtime,cached_at,last_used_at) "
      "VALUES(?, 'song.mp3', 4096, 1000, 1, 1)");
  cache.bindText(1, remoteId);
  cache.step();
  page = queryPage(db, TrackFilter{.dedupe = true}, TrackSort{}, 0, 10);
  REQUIRE(page.total == 1);
  CHECK(page.items.front().id == remoteId);
  choices = alternates(db, remoteId);
  REQUIRE(choices.size() == 2);
  CHECK(choices[0].id == remoteId);

  auto clearKey = db.prepare("UPDATE tracks SET group_key=NULL WHERE id=?");
  clearKey.bindText(1, localId);
  clearKey.step();
  CHECK(backfillGroupKeys(db) == 1);
  CHECK(getById(db, localId)->id == localId);
}

TEST_CASE("repo_tracks: loadScanIndex returns size mtime and tombstone state", "[repo_tracks]") {
  Database db = freshDb();
  db.prepare("INSERT INTO roots (id, path, enabled, added_at) VALUES ('r1', '/m', 1, 0)").step();
  db.prepare("INSERT INTO roots (id, path, enabled, added_at) VALUES ('r2', '/n', 1, 0)").step();

  std::string a, b, other;
  {
    auto txn = db.begin();
    auto inA = basicInput("r1", "a.mp3", "Song A");
    inA.size = 111;
    inA.mtime = 222;
    a = upsertFromScan(db, inA, 1000, "dev-a");
    b = upsertFromScan(db, basicInput("r1", "sub/b.mp3", "Song B"), 1000, "dev-a");
    other = upsertFromScan(db, basicInput("r2", "a.mp3", "Other root"), 1000, "dev-a");
    // b 的文件消失了，留下墓碑。
    softDeleteMissing(db, "r1", {"a.mp3"}, 2000, "dev-a");
    txn.commit();
  }

  auto index = yinxia::db::loadScanIndex(db, "r1");

  // 只认 r1，别的 root 同名 path 不该混进来。
  REQUIRE(index.size() == 2);
  REQUIRE(index.count("a.mp3") == 1);
  CHECK(index.at("a.mp3").id == a);
  CHECK(index.at("a.mp3").size == 111);
  CHECK(index.at("a.mp3").mtime == 222);
  CHECK_FALSE(index.at("a.mp3").deleted);

  // 墓碑行必须出现在索引里，否则文件复现时会被当成新文件再插一遍。
  REQUIRE(index.count("sub/b.mp3") == 1);
  CHECK(index.at("sub/b.mp3").id == b);
  CHECK(index.at("sub/b.mp3").deleted);

  CHECK(yinxia::db::loadScanIndex(db, "r2").size() == 1);
  CHECK(yinxia::db::loadScanIndex(db, "nope").empty());
}

TEST_CASE("repo_tracks: random sort is deterministic per seed and changes across days",
          "[repo_tracks]") {
  Database db = freshDb();
  db.prepare("INSERT INTO roots (id, path, enabled, added_at) VALUES ('r1', '/m', 1, 0)").step();

  std::vector<std::string> inserted;
  {
    auto txn = db.begin();
    for (int i = 0; i < 12; ++i) {
      auto id = upsertFromScan(db,
                               basicInput("r1", "song_" + std::to_string(i) + ".mp3",
                                          "Song " + std::to_string(i)),
                               1000 + i, "dev-a");
      inserted.push_back(id);
    }
    txn.commit();
  }

  constexpr int64_t kDay1 = 1797264000000LL; // 2026-12-15 00:00:00 +08:00
  constexpr int64_t kDay2 = kDay1 + 86400000LL;

  TrackSort day1{TrackSortField::kRandom, false, kDay1};
  TrackSort day2{TrackSortField::kRandom, false, kDay2};

  auto full1 = queryPage(db, {}, day1, 0, 20);
  auto full1Again = queryPage(db, {}, day1, 0, 20);
  REQUIRE(full1.total == 12);
  REQUIRE(full1.items.size() == 12);

  std::vector<std::string> order1, order1Again;
  for (const auto& t : full1.items) order1.push_back(t.id);
  for (const auto& t : full1Again.items) order1Again.push_back(t.id);
  CHECK(order1 == order1Again);

  // 分页拼起来必须和整页一模一样，不重复也不漏曲。
  auto p1 = queryPage(db, {}, day1, 0, 5);
  auto p2 = queryPage(db, {}, day1, 5, 5);
  auto p3 = queryPage(db, {}, day1, 10, 5);
  std::vector<std::string> paged;
  for (const auto& t : p1.items) paged.push_back(t.id);
  for (const auto& t : p2.items) paged.push_back(t.id);
  for (const auto& t : p3.items) paged.push_back(t.id);
  CHECK(paged == order1);

  // 换一天（新种子）顺序要变，且依然包含全部 12 首。
  auto full2 = queryPage(db, {}, day2, 0, 20);
  std::vector<std::string> order2;
  for (const auto& t : full2.items) order2.push_back(t.id);
  CHECK(order2 != order1);
  auto sorted1 = order1;
  auto sorted2 = order2;
  std::sort(sorted1.begin(), sorted1.end());
  std::sort(sorted2.begin(), sorted2.end());
  CHECK(sorted1 == sorted2);
}

TEST_CASE("repo_tracks: sourceKind supports exact match and !exclude prefix", "[repo_tracks]") {
  Database db = freshDb();
  db.prepare(
      "INSERT INTO roots(id,path,enabled,added_at,kind,priority) "
      "VALUES('r-local','C:/music',1,0,'local',10),"
      "('r-gdrive','gdrive://folder/abc',1,0,'gdrive',30),"
      "('r-syno','synology://mynas/music',1,0,'synology',25)")
      .step();
  {
    auto tx = db.begin();
    upsertFromScan(db, basicInput("r-local", "a.mp3", "Local A"), 1, "dev");
    upsertFromScan(db, basicInput("r-gdrive", "b.mp3", "Drive B"), 2, "dev");
    upsertFromScan(db, basicInput("r-syno", "c.mp3", "Syno C"), 3, "dev");
    tx.commit();
  }

  auto onlySyno = queryPage(db, TrackFilter{.sourceKind = "synology"}, TrackSort{}, 0, 10);
  REQUIRE(onlySyno.total == 1);
  CHECK(onlySyno.items.front().title == "Syno C");

  auto noSyno = queryPage(db, TrackFilter{.sourceKind = "!synology"}, TrackSort{}, 0, 10);
  REQUIRE(noSyno.total == 2);
  for (const auto& t : noSyno.items) {
    CHECK(t.title != "Syno C");
  }
}
