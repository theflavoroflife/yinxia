// 覆盖 core/src/ffi/handlers_library.cpp：library.* 全部方法经完整的 C ABI 链路
//（yx_init 打开真实库文件 -> yx_call -> JSON 信封）访问数据库。
//
// 做法：先用 db/ 层往临时目录里的 yinxia.db 塞几条 track，再 yx_init 打开同一个
// 文件——这样测的是"handler 能不能从 ctx 的连接里读到已有数据"，而不是让
// handler 自己造数据。
//
// 注意：TEST_CASE 名字一律 ASCII（design.md §16.7 第 4 条踩坑记录）。
#include "ffi_test_util.h"

using namespace yxtest;

namespace {

// 两个根、三首曲目：r1 下 Alpha(Ann)/Bravo(Bob)，r2 下 Charlie(Ann)。
// 路径带目录层级，顺便给 library.folders.query 用。
std::vector<std::string> seed(const TempDir& dir) {
  using namespace yinxia::db;
  Database db = Database::open(dir.dbPath());
  migrate(db);
  db.prepare("INSERT INTO roots (id, path, enabled, added_at) VALUES ('r1', '/m1', 1, 1)").step();
  db.prepare("INSERT INTO roots (id, path, enabled, added_at) VALUES ('r2', '/m2', 1, 2)").step();

  auto make = [](std::string rootId, std::string path, std::string title, std::string artist) {
    ScanTrackInput in;
    in.rootId = std::move(rootId);
    in.path = std::move(path);
    in.title = std::move(title);
    in.artist = std::move(artist);
    in.album = "Album";
    in.albumArtist = in.artist;
    in.durationMs = 1000;
    in.size = 10;
    in.mtime = 10;
    in.format = std::string("mp3");
    return in;
  };

  std::vector<std::string> ids;
  auto txn = db.begin();
  ids.push_back(upsertFromScan(db, make("r1", "Ann/a.mp3", "Alpha", "Ann"), 1000, "dev-a"));
  ids.push_back(upsertFromScan(db, make("r1", "Bob/b.mp3", "Bravo", "Bob"), 2000, "dev-a"));
  ids.push_back(upsertFromScan(db, make("r2", "c.mp3", "Charlie", "Ann"), 3000, "dev-a"));
  txn.commit();
  return ids;
}

} // namespace

TEST_CASE("library.tracks.get returns the full track payload", "[ffi][library]") {
  TempDir dir;
  auto ids = seed(dir);
  Ctx ctx;
  openCtx(ctx, dir);

  auto track = data(ctx.ptr, "library.tracks.get", json{{"id", ids[0]}}.dump())["track"];
  CHECK(track["id"] == ids[0]);
  CHECK(track["title"] == "Alpha");
  CHECK(track["rootId"] == "r1");
  CHECK(track["format"] == "mp3");
  // 可选字段即使为空也出现在结果里，值为 null——前端不用对每个字段判断存在性。
  REQUIRE(track.contains("coverId"));
  CHECK(track["coverId"].is_null());
  CHECK(track["deletedAt"].is_null());
}

TEST_CASE("library.tracks.get reports not_found for an unknown id", "[ffi][library]") {
  TempDir dir;
  seed(dir);
  Ctx ctx;
  openCtx(ctx, dir);
  CHECK(errorCode(ctx.ptr, "library.tracks.get", R"({"id":"missing"})") == "not_found");
}

TEST_CASE("library.tracks.get rejects a missing id argument", "[ffi][library]") {
  TempDir dir;
  Ctx ctx;
  openCtx(ctx, dir);
  CHECK(errorCode(ctx.ptr, "library.tracks.get", "{}") == "invalid_arg");
}

TEST_CASE("library.tracks.getMany returns each existing track once including tombstones",
          "[ffi][library]") {
  TempDir dir;
  auto ids = seed(dir);
  {
    auto db = yinxia::db::Database::open(dir.dbPath());
    auto txn = db.begin();
    REQUIRE(yinxia::db::softDeleteMissing(db, "r2", {}, 4000, "dev-a") ==
            std::vector<std::string>{ids[2]});
    txn.commit();
  }
  Ctx ctx;
  openCtx(ctx, dir);

  auto items = data(ctx.ptr, "library.tracks.getMany",
                    json{{"ids", {ids[2], "missing", ids[0], ids[2]}}}.dump())["items"];
  REQUIRE(items.size() == 2);
  for (const auto& item : items) {
    auto single = data(ctx.ptr, "library.tracks.get",
                       json{{"id", item.at("id")}}.dump());
    CHECK(item == single["track"]);
  }
}

TEST_CASE("library.tracks.getMany validates batch size and id types", "[ffi][library]") {
  TempDir dir;
  Ctx ctx;
  openCtx(ctx, dir);
  CHECK(errorCode(ctx.ptr, "library.tracks.getMany", R"({"ids":[]})") == "invalid_arg");
  CHECK(errorCode(ctx.ptr, "library.tracks.getMany", R"({"ids":[""]})") == "invalid_arg");
  CHECK(errorCode(ctx.ptr, "library.tracks.getMany", R"({"ids":[42]})") == "invalid_arg");
  const std::vector<std::string> ids(500, "missing");
  CHECK(data(ctx.ptr, "library.tracks.getMany", json{{"ids", ids}}.dump())["items"].empty());
  const std::vector<std::string> oversized(501, "missing");
  CHECK(errorCode(ctx.ptr, "library.tracks.getMany",
                  json{{"ids", oversized}}.dump()) == "invalid_arg");
}

TEST_CASE("library.tracks.query returns total and items with defaults", "[ffi][library]") {
  TempDir dir;
  seed(dir);
  Ctx ctx;
  openCtx(ctx, dir);

  auto res = data(ctx.ptr, "library.tracks.query");
  CHECK(res["total"] == 3);
  REQUIRE(res["items"].size() == 3);
  CHECK(res["items"][0]["title"] == "Charlie"); // 默认 addedAt 倒序
}

TEST_CASE("library.tracks.query applies filter and sort", "[ffi][library]") {
  TempDir dir;
  seed(dir);
  Ctx ctx;
  openCtx(ctx, dir);

  CHECK(data(ctx.ptr, "library.tracks.query", R"({"filter":{"rootId":"r1"}})")["total"] == 2);
  CHECK(data(ctx.ptr, "library.tracks.query", R"({"filter":{"search":"Ann"}})")["total"] == 2);

  auto sorted = data(ctx.ptr, "library.tracks.query",
                     R"({"sort":{"field":"title","desc":false},"offset":1,"limit":1})");
  REQUIRE(sorted["items"].size() == 1);
  CHECK(sorted["total"] == 3); // total 不受分页影响
  CHECK(sorted["items"][0]["title"] == "Bravo");
}

TEST_CASE("library.tracks.query filters by the album and artist keys", "[ffi][library]") {
  TempDir dir;
  seed(dir);
  Ctx ctx;
  openCtx(ctx, dir);

  // 专辑详情页：按 (albumArtist, album) 组合精确取——seed 里 Ann 有两首
  // 分属两个 root，都该进来。
  auto byAlbum = data(ctx.ptr, "library.tracks.query",
                      R"({"filter":{"albumArtist":"Ann","album":"Album"}})");
  CHECK(byAlbum["total"] == 2);
  REQUIRE(byAlbum["items"].size() == 2);

  // 艺术家详情页：按 artist 精确取（与 queryArtists 的分组键一致）。
  auto byArtist = data(ctx.ptr, "library.tracks.query",
                       R"({"filter":{"artist":"Bob"}})");
  CHECK(byArtist["total"] == 1);
  CHECK(byArtist["items"][0]["title"] == "Bravo");

  // 只给组合的一半也生效：过滤强度由调用方决定。
  CHECK(data(ctx.ptr, "library.tracks.query", R"({"filter":{"album":"Album"}})")["total"] == 3);

  // 空串是合法值（"未知专辑"那一堆），区别于"没给这个键"（上面那个 total==3）。
  CHECK(data(ctx.ptr, "library.tracks.query",
             R"({"filter":{"album":"","albumArtist":""}})")["total"] == 0);

  // 和 search 可以叠加：Ann 的两首里标题含 "Alpha" 的只有一首。
  CHECK(data(ctx.ptr, "library.tracks.query",
             R"({"filter":{"albumArtist":"Ann","album":"Album","search":"Alpha"}})")["total"] == 1);
}

TEST_CASE("library.tracks.query rejects bad arguments", "[ffi][library]") {
  TempDir dir;
  Ctx ctx;
  openCtx(ctx, dir);

  CHECK(errorCode(ctx.ptr, "library.tracks.query", R"({"limit":0})") == "invalid_arg");
  CHECK(errorCode(ctx.ptr, "library.tracks.query", R"({"limit":5000})") == "invalid_arg");
  CHECK(errorCode(ctx.ptr, "library.tracks.query", R"({"offset":-1})") == "invalid_arg");
  CHECK(errorCode(ctx.ptr, "library.tracks.query", R"({"sort":{"field":"nope"}})") == "invalid_arg");
  CHECK(errorCode(ctx.ptr, "library.tracks.query", R"({"filter":"x"})") == "invalid_arg");
}

TEST_CASE("library.roots lists roots with their live track counts", "[ffi][library]") {
  TempDir dir;
  seed(dir);
  Ctx ctx;
  openCtx(ctx, dir);

  auto items = data(ctx.ptr, "library.roots")["items"];
  REQUIRE(items.size() == 2);
  CHECK(items[0]["id"] == "r1"); // 按 addedAt 升序
  CHECK(items[0]["path"] == "/m1");
  CHECK(items[0]["enabled"] == true);
  CHECK(items[0]["count"] == 2);
  CHECK(items[1]["count"] == 1);
}

TEST_CASE("library.addRoot is idempotent for the same path", "[ffi][library]") {
  TempDir dir;
  Ctx ctx;
  openCtx(ctx, dir);

  auto first = data(ctx.ptr, "library.addRoot", R"({"path":"/music"})")["rootId"].get<std::string>();
  CHECK(first.size() == 36);
  auto again = data(ctx.ptr, "library.addRoot", R"({"path":"/music"})")["rootId"].get<std::string>();
  CHECK(again == first);
  CHECK(data(ctx.ptr, "library.roots")["items"].size() == 1);

  CHECK(errorCode(ctx.ptr, "library.addRoot", "{}") == "invalid_arg");
  CHECK(errorCode(ctx.ptr, "library.addRoot", R"({"path":""})") == "invalid_arg");
}

TEST_CASE("library.removeRoot drops the root and its tracks", "[ffi][library]") {
  TempDir dir;
  seed(dir);
  Ctx ctx;
  openCtx(ctx, dir);

  data(ctx.ptr, "library.removeRoot", R"({"rootId":"r1","deleteTracks":true})");
  CHECK(data(ctx.ptr, "library.roots")["items"].size() == 1);
  CHECK(data(ctx.ptr, "library.tracks.query")["total"] == 1); // 只剩 r2 下那首

  CHECK(errorCode(ctx.ptr, "library.removeRoot", R"({"rootId":"nope"})") == "not_found");
  CHECK(errorCode(ctx.ptr, "library.removeRoot", "{}") == "invalid_arg");
}

TEST_CASE("library.rebasePaths rewrites stored absolute paths", "[ffi][library]") {
  TempDir dir;
  Ctx ctx;
  openCtx(ctx, dir);

  // 先登记成「旧容器」里的路径，再模拟重装后的启动：整个前缀换成新容器。
  const auto rootId = data(ctx.ptr, "library.addRoot", R"({"path":"/old/Documents/Music/x"})")["rootId"]
                          .get<std::string>();
  auto first = data(ctx.ptr, "library.rebasePaths", R"({"from":"/old","to":"/new"})");
  CHECK(first["roots"] == 1);
  CHECK(first["downloads"] == 0);

  auto items = data(ctx.ptr, "library.roots")["items"];
  REQUIRE(items.size() == 1);
  CHECK(items[0]["id"] == rootId); // 根还是原来那个，只改了路径
  CHECK(items[0]["path"] == "/new/Documents/Music/x");

  // 旧前缀下已经没有东西了：再搬一次什么都不做。
  auto again = data(ctx.ptr, "library.rebasePaths", R"({"from":"/old","to":"/new"})");
  CHECK(again["roots"] == 0);

  CHECK(errorCode(ctx.ptr, "library.rebasePaths", R"({"from":"","to":"/new"})") == "invalid_arg");
  CHECK(errorCode(ctx.ptr, "library.rebasePaths", R"({"from":"/old","to":""})") == "invalid_arg");
  CHECK(errorCode(ctx.ptr, "library.rebasePaths", "{}") == "invalid_arg");
  CHECK(errorCode(ctx.ptr, "library.rebasePaths", R"({"from":1,"to":"/new"})") == "invalid_arg");
}

TEST_CASE("library.stats aggregates the library and a single root", "[ffi][library]") {
  TempDir dir;
  seed(dir);
  Ctx ctx;
  openCtx(ctx, dir);

  auto all = data(ctx.ptr, "library.stats");
  CHECK(all["tracks"] == 3);
  CHECK(all["albums"] == 2); // (Ann, Album) 与 (Bob, Album)
  CHECK(all["artists"] == 2);
  CHECK(all["durationMs"] == 3000);
  CHECK(all["sizeBytes"] == 30);

  auto one = data(ctx.ptr, "library.stats", R"({"rootId":"r2"})");
  CHECK(one["tracks"] == 1);
  CHECK(one["albums"] == 1);
}

TEST_CASE("library.albums.query groups and paginates", "[ffi][library]") {
  TempDir dir;
  seed(dir);
  Ctx ctx;
  openCtx(ctx, dir);

  auto res = data(ctx.ptr, "library.albums.query");
  CHECK(res["total"] == 2);
  REQUIRE(res["items"].size() == 2);
  CHECK(res["items"][0]["albumArtist"] == "Ann"); // album_artist 升序
  CHECK(res["items"][0]["album"] == "Album");
  CHECK(res["items"][0]["trackCount"] == 2);
  CHECK(res["items"][0]["year"].is_null());

  auto filtered = data(ctx.ptr, "library.albums.query", R"({"filter":{"search":"Bob"}})");
  CHECK(filtered["total"] == 1);
  CHECK(errorCode(ctx.ptr, "library.albums.query", R"({"filter":[1]})") == "invalid_arg");
}

TEST_CASE("library.artists.query counts tracks and albums", "[ffi][library]") {
  TempDir dir;
  seed(dir);
  Ctx ctx;
  openCtx(ctx, dir);

  auto res = data(ctx.ptr, "library.artists.query");
  CHECK(res["total"] == 2);
  REQUIRE(res["items"].size() == 2);
  CHECK(res["items"][0]["artist"] == "Ann");
  CHECK(res["items"][0]["trackCount"] == 2);
  CHECK(res["items"][0]["albumCount"] == 1);
  CHECK(res["items"][0]["durationMs"] == 2000);

  CHECK(data(ctx.ptr, "library.artists.query", R"({"filter":{"search":"Bo"}})")["total"] == 1);
}

TEST_CASE("library.folders.query returns a nested tree", "[ffi][library]") {
  TempDir dir;
  seed(dir);
  Ctx ctx;
  openCtx(ctx, dir);

  auto tree = data(ctx.ptr, "library.folders.query", R"({"rootId":"r1"})")["tree"];
  CHECK(tree["trackCount"] == 0); // r1 下两首都在子目录里
  REQUIRE(tree["children"].size() == 2);
  CHECK(tree["children"][0]["name"] == "Ann");
  CHECK(tree["children"][0]["path"] == "Ann");
  CHECK(tree["children"][0]["trackCount"] == 1);
  CHECK(tree["children"][0]["children"].empty());

  // r2 下那首直接挂在根上。
  auto flat = data(ctx.ptr, "library.folders.query", R"({"rootId":"r2"})")["tree"];
  CHECK(flat["trackCount"] == 1);
  CHECK(flat["children"].empty());

  CHECK(errorCode(ctx.ptr, "library.folders.query", R"({"rootId":"nope"})") == "not_found");
}
