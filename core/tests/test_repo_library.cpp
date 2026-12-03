#include <catch2/catch_test_macros.hpp>

#include "db/migrations.h"
#include "db/repo_library.h"
#include "db/repo_roots.h"
#include "db/repo_tracks.h"

using namespace yinxia::db;

namespace {

struct Fixture {
  Database db = Database::open(":memory:");
  std::string rootA;
  std::string rootB;

  Fixture() {
    migrate(db);
    auto txn = db.begin();
    rootA = addRoot(db, "/a", 100);
    rootB = addRoot(db, "/b", 200);
    txn.commit();
  }

  // 一首曲目：path 决定目录树，artist/album 决定聚合分组。
  std::string add(const std::string& rootId,
                  const std::string& path,
                  const std::string& artist,
                  const std::string& album,
                  const std::string& albumArtist,
                  int64_t durationMs,
                  int64_t size,
                  std::optional<int64_t> year = std::nullopt,
                  std::optional<std::string> coverId = std::nullopt) {
    ScanTrackInput in;
    in.rootId = rootId;
    in.path = path;
    in.title = path;
    in.artist = artist;
    in.album = album;
    in.albumArtist = albumArtist;
    in.durationMs = durationMs;
    in.size = size;
    in.mtime = 1;
    in.year = year;
    in.coverId = std::move(coverId);
    auto txn = db.begin();
    auto id = upsertFromScan(db, in, 1000, "dev");
    txn.commit();
    return id;
  }
};

} // namespace

TEST_CASE("repo_library: queryStats aggregates the whole library", "[repo_library]") {
  Fixture f;
  f.add(f.rootA, "Ann/One/01.mp3", "Ann", "One", "Ann", 1000, 10);
  f.add(f.rootA, "Ann/One/02.mp3", "Ann", "One", "Ann", 2000, 20);
  f.add(f.rootB, "Bob/Two/01.mp3", "Bob", "Two", "Bob", 3000, 30);

  auto all = queryStats(f.db);
  CHECK(all.tracks == 3);
  CHECK(all.albums == 2);
  CHECK(all.artists == 2);
  CHECK(all.durationMs == 6000);
  CHECK(all.sizeBytes == 60);

  auto justA = queryStats(f.db, std::string_view(f.rootA));
  CHECK(justA.tracks == 2);
  CHECK(justA.albums == 1);
  CHECK(justA.sizeBytes == 30);
}

TEST_CASE("repo_library: queryStats ignores tombstones", "[repo_library]") {
  Fixture f;
  f.add(f.rootA, "1.mp3", "Ann", "One", "Ann", 1000, 10);
  f.add(f.rootA, "2.mp3", "Bob", "Two", "Bob", 1000, 10);
  {
    auto txn = f.db.begin();
    softDeleteMissing(f.db, f.rootA, {"1.mp3"}, 2000, "dev");
    txn.commit();
  }

  auto stats = queryStats(f.db);
  CHECK(stats.tracks == 1);
  CHECK(stats.artists == 1);
  CHECK(stats.durationMs == 1000);
}

TEST_CASE("repo_library: queryStats on an empty library returns zeros", "[repo_library]") {
  Fixture f;
  auto stats = queryStats(f.db);
  CHECK(stats.tracks == 0);
  CHECK(stats.albums == 0);
  CHECK(stats.durationMs == 0); // COALESCE 兜底，不是 NULL
  CHECK(stats.sizeBytes == 0);
}

TEST_CASE("repo_library: queryAlbums groups by album artist and album", "[repo_library]") {
  Fixture f;
  f.add(f.rootA, "1.mp3", "Ann", "One", "Ann", 1000, 10, 1999, std::string("cov1"));
  f.add(f.rootA, "2.mp3", "Guest", "One", "Ann", 2000, 10, 2001); // 同专辑、不同演唱者
  f.add(f.rootA, "3.mp3", "Bob", "Two", "Bob", 3000, 10);

  auto page = queryAlbums(f.db, std::nullopt, 0, 10);
  CHECK(page.total == 2);
  REQUIRE(page.items.size() == 2);
  CHECK(page.items[0].albumArtist == "Ann"); // album_artist, album 升序
  CHECK(page.items[0].album == "One");
  CHECK(page.items[0].trackCount == 2);
  CHECK(page.items[0].durationMs == 3000);
  CHECK(page.items[0].year == 1999); // 取该专辑里最小的非空 year
  CHECK(page.items[0].coverId == "cov1");
  CHECK_FALSE(page.items[1].year.has_value());
  CHECK_FALSE(page.items[1].coverId.has_value());
}

TEST_CASE("repo_library: queryAlbums filters and paginates", "[repo_library]") {
  Fixture f;
  f.add(f.rootA, "1.mp3", "Ann", "Alpha", "Ann", 1000, 10);
  f.add(f.rootA, "2.mp3", "Bob", "Bravo", "Bob", 1000, 10);
  f.add(f.rootA, "3.mp3", "Cid", "Charlie", "Cid", 1000, 10);

  auto filtered = queryAlbums(f.db, std::string_view("ravo"), 0, 10);
  CHECK(filtered.total == 1);
  REQUIRE(filtered.items.size() == 1);
  CHECK(filtered.items[0].album == "Bravo");

  // 专辑艺术家命中也算。
  CHECK(queryAlbums(f.db, std::string_view("Cid"), 0, 10).total == 1);

  auto paged = queryAlbums(f.db, std::nullopt, 1, 1);
  CHECK(paged.total == 3); // total 不受分页影响
  REQUIRE(paged.items.size() == 1);
  CHECK(paged.items[0].album == "Bravo");
}

TEST_CASE("repo_library: album and artist aggregates can dedupe alternate sources", "[repo_library]") {
  Fixture f;
  f.add(f.rootA, "song.mp3", "Ann", "One", "Ann", 180000, 10);
  f.add(f.rootB, "song.mp3", "Ann", "One", "Ann", 180000, 20);

  const auto albums = queryAlbums(f.db, std::nullopt, 0, 10, true);
  REQUIRE(albums.total == 1);
  REQUIRE(albums.items.size() == 1);
  CHECK(albums.items[0].trackCount == 1);
  CHECK(albums.items[0].durationMs == 180000);

  const auto artists = queryArtists(f.db, std::nullopt, 0, 10, true);
  REQUIRE(artists.total == 1);
  REQUIRE(artists.items.size() == 1);
  CHECK(artists.items[0].trackCount == 1);
  CHECK(artists.items[0].albumCount == 1);
  CHECK(artists.items[0].durationMs == 180000);
}

TEST_CASE("repo_library: queryArtists counts tracks and albums", "[repo_library]") {
  Fixture f;
  f.add(f.rootA, "1.mp3", "Ann", "One", "Ann", 1000, 10);
  f.add(f.rootA, "2.mp3", "Ann", "Two", "Ann", 2000, 10);
  f.add(f.rootA, "3.mp3", "Ann", "Two", "Ann", 3000, 10);
  f.add(f.rootA, "4.mp3", "Bob", "Three", "Bob", 1000, 10);

  auto page = queryArtists(f.db, std::nullopt, 0, 10);
  CHECK(page.total == 2);
  REQUIRE(page.items.size() == 2);
  CHECK(page.items[0].artist == "Ann");
  CHECK(page.items[0].trackCount == 3);
  CHECK(page.items[0].albumCount == 2);
  CHECK(page.items[0].durationMs == 6000);

  auto filtered = queryArtists(f.db, std::string_view("Bo"), 0, 10);
  CHECK(filtered.total == 1);
  REQUIRE(filtered.items.size() == 1);
  CHECK(filtered.items[0].artist == "Bob");
}

TEST_CASE("repo_library: queryFolders builds a tree from relative paths", "[repo_library]") {
  Fixture f;
  f.add(f.rootA, "Ann/One/01.mp3", "Ann", "One", "Ann", 1000, 10);
  f.add(f.rootA, "Ann/One/02.mp3", "Ann", "One", "Ann", 1000, 10);
  f.add(f.rootA, "Ann/Two/01.mp3", "Ann", "Two", "Ann", 1000, 10);
  f.add(f.rootA, "loose.mp3", "Ann", "", "Ann", 1000, 10); // 直接挂在根下
  f.add(f.rootB, "Other/01.mp3", "Bob", "Three", "Bob", 1000, 10);

  auto tree = queryFolders(f.db, f.rootA);
  CHECK(tree.trackCount == 1); // 只算直接挂在这一层的
  REQUIRE(tree.children.size() == 1);
  const auto& ann = tree.children[0];
  CHECK(ann.name == "Ann");
  CHECK(ann.path == "Ann");
  CHECK(ann.trackCount == 0); // 曲目都在子目录里
  REQUIRE(ann.children.size() == 2);
  CHECK(ann.children[0].name == "One");
  CHECK(ann.children[0].path == "Ann/One");
  CHECK(ann.children[0].trackCount == 2);
  CHECK(ann.children[1].name == "Two");
  CHECK(ann.children[1].trackCount == 1);

  // 另一个根互不干扰。
  auto other = queryFolders(f.db, f.rootB);
  REQUIRE(other.children.size() == 1);
  CHECK(other.children[0].name == "Other");
}

TEST_CASE("repo_library: queryFolders on an empty root returns an empty node", "[repo_library]") {
  Fixture f;
  auto tree = queryFolders(f.db, f.rootA);
  CHECK(tree.trackCount == 0);
  CHECK(tree.children.empty());
  // 不存在的根不报错，同样返回空树。
  CHECK(queryFolders(f.db, "nope").children.empty());
}

// —— §6.2 封面优先级第三级：同专辑其他曲目 ————————————————————

TEST_CASE("repo_library: findAlbumCoverId borrows from the same album", "[repo_library]") {
  Fixture f;
  const std::string cover(40, 'a');
  f.add(f.rootA, "Ann/One/01.mp3", "Ann", "One", "Ann", 1000, 10, std::nullopt, cover);
  f.add(f.rootA, "Ann/One/02.mp3", "Ann", "One", "Ann", 1000, 10);

  CHECK(findAlbumCoverId(f.db, "Ann", "One") == cover);
  // 专辑对不上的不借。
  CHECK_FALSE(findAlbumCoverId(f.db, "Ann", "Two").has_value());
  CHECK_FALSE(findAlbumCoverId(f.db, "Bob", "One").has_value());
}

TEST_CASE("repo_library: findAlbumCoverId is stable across calls", "[repo_library]") {
  // 同一张专辑每次都该给出同一张封面，否则 UI 上封面会随查询顺序抖动。
  Fixture f;
  const std::string first(40, '1');
  const std::string second(40, '2');
  f.add(f.rootA, "Ann/One/09.mp3", "Ann", "One", "Ann", 1000, 10, std::nullopt, second);
  f.add(f.rootA, "Ann/One/01.mp3", "Ann", "One", "Ann", 1000, 10, std::nullopt, first);

  CHECK(findAlbumCoverId(f.db, "Ann", "One") == first); // path 最小的那条
  CHECK(findAlbumCoverId(f.db, "Ann", "One") == first);
}

TEST_CASE("repo_library: findAlbumCoverId ignores tombstoned tracks", "[repo_library]") {
  Fixture f;
  const std::string cover(40, 'a');
  f.add(f.rootA, "Ann/One/01.mp3", "Ann", "One", "Ann", 1000, 10, std::nullopt, cover);
  f.add(f.rootA, "Ann/One/02.mp3", "Ann", "One", "Ann", 1000, 10);

  auto txn = f.db.begin();
  softDeleteMissing(f.db, f.rootA, {"Ann/One/02.mp3"}, 2000, "dev");
  txn.commit();

  // 带封面的那条被打了墓碑，剩下的那条自己没有封面——不该借到一张已删除的。
  CHECK_FALSE(findAlbumCoverId(f.db, "Ann", "One").has_value());
}

TEST_CASE("repo_library: findAlbumCoverId refuses the empty album identity",
          "[repo_library]") {
  // album 和 album_artist 都为空 = "所有没标签的歌"，不是一张专辑。
  // 随便挑一张封面挂上去会让几百首不相干的曲目共用同一张图。
  Fixture f;
  const std::string cover(40, 'a');
  f.add(f.rootA, "loose/01.mp3", "", "", "", 1000, 10, std::nullopt, cover);
  f.add(f.rootA, "loose/02.mp3", "", "", "", 1000, 10);

  CHECK_FALSE(findAlbumCoverId(f.db, "", "").has_value());
}
