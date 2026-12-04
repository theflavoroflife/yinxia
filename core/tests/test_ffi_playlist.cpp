// 覆盖 ffi/handlers_playlist.cpp 与 ffi/handlers_playback.cpp：
// playlist.* / favorite.* / history.* / playstate.* 经完整 C ABI 链路的行为。
//
// 注意：TEST_CASE 名字一律 ASCII（design.md §16.7 第 4 条踩坑记录）。
#include "ffi_test_util.h"

using namespace yxtest;

namespace {

// 建一个歌单并塞进指定的曲目，返回 {playlistId, itemIds}。
std::pair<std::string, std::vector<std::string>> makePlaylist(
    yx_ctx* ctx, const std::vector<std::string>& trackIds) {
  auto id = data(ctx, "playlist.create", R"({"name":"Mix"})")["id"].get<std::string>();
  auto res = data(ctx, "playlist.addItems",
                  json{{"id", id}, {"trackIds", trackIds}}.dump());
  return {id, res["itemIds"].get<std::vector<std::string>>()};
}

// 按当前顺序取出歌单里每条 item 的 trackId，方便断言排序。
std::vector<std::string> itemTrackIds(yx_ctx* ctx, const std::string& playlistId) {
  auto items = data(ctx, "playlist.items", json{{"id", playlistId}}.dump())["items"];
  std::vector<std::string> out;
  for (const auto& i : items) out.push_back(i["trackId"].get<std::string>());
  return out;
}

} // namespace

TEST_CASE("playlist.create then playlist.list round-trips", "[ffi][playlist]") {
  TempDir dir;
  Ctx ctx;
  openCtx(ctx, dir);

  CHECK(data(ctx.ptr, "playlist.list")["items"].empty());

  auto first = data(ctx.ptr, "playlist.create", R"({"name":"Alpha"})")["id"].get<std::string>();
  auto second = data(ctx.ptr, "playlist.create", R"({"name":"Bravo"})")["id"].get<std::string>();

  auto items = data(ctx.ptr, "playlist.list")["items"];
  REQUIRE(items.size() == 2);
  // 新歌单追加在末尾，列表按 sort_key 升序。
  CHECK(items[0]["id"] == first);
  CHECK(items[1]["id"] == second);
  CHECK(items[1]["name"] == "Bravo");
  CHECK(items[0]["sortKey"].get<std::string>() < items[1]["sortKey"].get<std::string>());
  // 写入时带上的是本机 device_id，不是测试里随手填的字符串。
  CHECK_FALSE(items[0]["deviceId"].get<std::string>().empty());
}

TEST_CASE("playlist.rename and playlist.delete take effect", "[ffi][playlist]") {
  TempDir dir;
  Ctx ctx;
  openCtx(ctx, dir);
  auto id = data(ctx.ptr, "playlist.create", R"({"name":"Old"})")["id"].get<std::string>();

  data(ctx.ptr, "playlist.rename", json{{"id", id}, {"name", "New"}}.dump());
  CHECK(data(ctx.ptr, "playlist.list")["items"][0]["name"] == "New");

  data(ctx.ptr, "playlist.delete", json{{"id", id}}.dump());
  CHECK(data(ctx.ptr, "playlist.list")["items"].empty());
  // 软删之后再改它，应当是 not_found 而不是 internal。
  CHECK(errorCode(ctx.ptr, "playlist.rename", json{{"id", id}, {"name", "X"}}.dump()) ==
        "not_found");
}

TEST_CASE("playlist handlers reject unknown ids with not_found", "[ffi][playlist]") {
  TempDir dir;
  Ctx ctx;
  openCtx(ctx, dir);

  CHECK(errorCode(ctx.ptr, "playlist.items", R"({"id":"nope"})") == "not_found");
  CHECK(errorCode(ctx.ptr, "playlist.delete", R"({"id":"nope"})") == "not_found");
  CHECK(errorCode(ctx.ptr, "playlist.create", "{}") == "invalid_arg");
  CHECK(errorCode(ctx.ptr, "playlist.rename", R"({"id":"nope"})") == "invalid_arg");
  CHECK(errorCode(ctx.ptr, "playlist.setLocalOnly", R"({"id":"nope"})") == "invalid_arg");
  CHECK(errorCode(ctx.ptr, "playlist.setLocalOnly", json{{"id", "nope"}, {"localOnly", true}}.dump()) ==
        "not_found");
}

namespace {

// 从 playlist.list 里按 id 找一条；没有返回 null。
json findPlaylist(yx_ctx* ctx, const std::string& id) {
  json items = data(ctx, "playlist.list")["items"]; // 先落成具名变量，别对临时对象里的子引用做 range-for
  for (const auto& p : items) {
    if (p["id"] == id) return p;
  }
  return json();
}

} // namespace

TEST_CASE("playlist.setLocalOnly detaches a playlist and re-syncs it under a new id",
          "[ffi][playlist]") {
  TempDir dir;
  auto tracks = seedTracks(dir, {"A", "B"});
  Ctx ctx;
  openCtx(ctx, dir);
  auto [id, itemIds] = makePlaylist(ctx.ptr, tracks);
  const int64_t logged = data(ctx.ptr, "sync.changes")["latestSeq"].get<int64_t>();

  // 新建时就标仅本机：不进 change_log。
  auto secret = data(ctx.ptr, "playlist.create", R"({"name":"Secret","localOnly":true})")["id"]
                    .get<std::string>();
  CHECK(findPlaylist(ctx.ptr, secret)["localOnly"] == true);
  CHECK(data(ctx.ptr, "sync.changes")["latestSeq"].get<int64_t>() == logged);

  // 同步 → 仅本机：id 不变，最后一条变更是 detach。
  auto res = data(ctx.ptr, "playlist.setLocalOnly", json{{"id", id}, {"localOnly", true}}.dump());
  CHECK(res["id"] == id);
  CHECK(findPlaylist(ctx.ptr, id)["localOnly"] == true);
  data(ctx.ptr, "playlist.rename", json{{"id", id}, {"name", "Renamed while detached"}}.dump());
  auto changes = data(ctx.ptr, "sync.changes", json{{"afterSeq", 0}}.dump())["changes"];
  REQUIRE_FALSE(changes.empty());
  CHECK(changes.back()["entity"] == "playlists");
  CHECK(changes.back()["entityId"] == id);
  CHECK(changes.back()["op"] == "detach");
  // detach 之后改名不再产生新行
  CHECK(data(ctx.ptr, "sync.changes")["latestSeq"].get<int64_t>() == logged + 1);

  // 仅本机 → 同步：返回新 id，旧 id 不在了，歌和顺序都在。
  auto back = data(ctx.ptr, "playlist.setLocalOnly", json{{"id", id}, {"localOnly", false}}.dump());
  const std::string newId = back["id"].get<std::string>();
  CHECK(newId != id);
  CHECK(findPlaylist(ctx.ptr, id).is_null());
  CHECK(findPlaylist(ctx.ptr, newId)["localOnly"] == false);
  CHECK(findPlaylist(ctx.ptr, newId)["name"] == "Renamed while detached");
  CHECK(itemTrackIds(ctx.ptr, newId) == tracks);
  // 新歌单 + 两条条目都发布了
  CHECK(data(ctx.ptr, "sync.changes")["latestSeq"].get<int64_t>() == logged + 4);
}

TEST_CASE("playlist.addItems appends in argument order", "[ffi][playlist]") {
  TempDir dir;
  auto tracks = seedTracks(dir, {"A", "B", "C"});
  Ctx ctx;
  openCtx(ctx, dir);

  auto [id, itemIds] = makePlaylist(ctx.ptr, tracks);
  REQUIRE(itemIds.size() == 3);
  CHECK(itemTrackIds(ctx.ptr, id) == tracks);
}

TEST_CASE("playlist.addItems with after inserts in the middle", "[ffi][playlist]") {
  TempDir dir;
  auto tracks = seedTracks(dir, {"A", "B", "C"});
  Ctx ctx;
  openCtx(ctx, dir);

  auto [id, itemIds] = makePlaylist(ctx.ptr, {tracks[0], tracks[1]});
  data(ctx.ptr, "playlist.addItems",
       json{{"id", id}, {"trackIds", {tracks[2]}}, {"after", itemIds[0]}}.dump());

  CHECK(itemTrackIds(ctx.ptr, id) == std::vector<std::string>{tracks[0], tracks[2], tracks[1]});
}

TEST_CASE("playlist.removeItems is all-or-nothing", "[ffi][playlist]") {
  TempDir dir;
  auto tracks = seedTracks(dir, {"A", "B", "C"});
  Ctx ctx;
  openCtx(ctx, dir);
  auto [id, itemIds] = makePlaylist(ctx.ptr, tracks);

  // 这一批里混进一个不存在的 item：整批都不该生效。
  CHECK(errorCode(ctx.ptr, "playlist.removeItems",
                  json{{"id", id}, {"itemIds", {itemIds[0], "ghost"}}}.dump()) == "not_found");
  CHECK(itemTrackIds(ctx.ptr, id).size() == 3);

  auto res = data(ctx.ptr, "playlist.removeItems",
                  json{{"id", id}, {"itemIds", {itemIds[0], itemIds[2]}}}.dump());
  CHECK(res["removed"] == 2);
  CHECK(itemTrackIds(ctx.ptr, id) == std::vector<std::string>{tracks[1]});
}

TEST_CASE("playlist.moveItem reorders with before and after anchors", "[ffi][playlist]") {
  TempDir dir;
  auto tracks = seedTracks(dir, {"A", "B", "C"});
  Ctx ctx;
  openCtx(ctx, dir);
  auto [id, itemIds] = makePlaylist(ctx.ptr, tracks);

  // A 挪到 C 之后 -> B, C, A
  data(ctx.ptr, "playlist.moveItem",
       json{{"id", id}, {"itemId", itemIds[0]}, {"afterItemId", itemIds[2]}}.dump());
  CHECK(itemTrackIds(ctx.ptr, id) ==
        std::vector<std::string>{tracks[1], tracks[2], tracks[0]});

  // C 挪到 B 之前 -> C, B, A
  data(ctx.ptr, "playlist.moveItem",
       json{{"id", id}, {"itemId", itemIds[2]}, {"beforeItemId", itemIds[1]}}.dump());
  CHECK(itemTrackIds(ctx.ptr, id) ==
        std::vector<std::string>{tracks[2], tracks[1], tracks[0]});

  // 不给锚点 = 挪到末尾 -> B, A, C
  data(ctx.ptr, "playlist.moveItem", json{{"id", id}, {"itemId", itemIds[2]}}.dump());
  CHECK(itemTrackIds(ctx.ptr, id) ==
        std::vector<std::string>{tracks[1], tracks[0], tracks[2]});
}

TEST_CASE("playlist.moveItem rejects two anchors at once", "[ffi][playlist]") {
  TempDir dir;
  auto tracks = seedTracks(dir, {"A", "B"});
  Ctx ctx;
  openCtx(ctx, dir);
  auto [id, itemIds] = makePlaylist(ctx.ptr, tracks);

  CHECK(errorCode(ctx.ptr, "playlist.moveItem",
                  json{{"id", id},
                       {"itemId", itemIds[0]},
                       {"beforeItemId", itemIds[1]},
                       {"afterItemId", itemIds[1]}}
                      .dump()) == "invalid_arg");
  CHECK(errorCode(ctx.ptr, "playlist.moveItem",
                  json{{"id", id}, {"itemId", "ghost"}}.dump()) == "not_found");
}

TEST_CASE("favorite.set toggles and favorite.list reflects it", "[ffi][favorite]") {
  TempDir dir;
  auto tracks = seedTracks(dir, {"A", "B"});
  Ctx ctx;
  openCtx(ctx, dir);

  CHECK(data(ctx.ptr, "favorite.list")["total"] == 0);

  data(ctx.ptr, "favorite.set", json{{"trackId", tracks[0]}, {"value", true}}.dump());
  data(ctx.ptr, "favorite.set", json{{"trackId", tracks[1]}, {"value", true}}.dump());
  auto listed = data(ctx.ptr, "favorite.list");
  CHECK(listed["total"] == 2);
  REQUIRE(listed["items"].size() == 2);

  data(ctx.ptr, "favorite.set", json{{"trackId", tracks[0]}, {"value", false}}.dump());
  listed = data(ctx.ptr, "favorite.list");
  CHECK(listed["total"] == 1);
  CHECK(listed["items"][0]["trackId"] == tracks[1]);

  // 取消一个从没收藏过的曲目是幂等的，不报错。
  data(ctx.ptr, "favorite.set", json{{"trackId", tracks[0]}, {"value", false}}.dump());
  CHECK(data(ctx.ptr, "favorite.list")["total"] == 1);
}

TEST_CASE("favorite.set validates its arguments", "[ffi][favorite]") {
  TempDir dir;
  auto tracks = seedTracks(dir, {"A"});
  Ctx ctx;
  openCtx(ctx, dir);

  CHECK(errorCode(ctx.ptr, "favorite.set", json{{"trackId", tracks[0]}}.dump()) == "invalid_arg");
  CHECK(errorCode(ctx.ptr, "favorite.set", R"({"trackId":"ghost","value":true})") == "not_found");
  CHECK(errorCode(ctx.ptr, "favorite.list", R"({"limit":0})") == "invalid_arg");
}

TEST_CASE("history.record then history.list returns newest first", "[ffi][history]") {
  TempDir dir;
  auto tracks = seedTracks(dir, {"A", "B"});
  Ctx ctx;
  openCtx(ctx, dir);

  data(ctx.ptr, "history.record",
       json{{"trackId", tracks[0]}, {"playedAt", 1000}, {"positionMs", 5}}.dump());
  data(ctx.ptr, "history.record",
       json{{"trackId", tracks[1]}, {"playedAt", 2000}, {"positionMs", 7}}.dump());

  auto items = data(ctx.ptr, "history.list")["items"];
  REQUIRE(items.size() == 2);
  CHECK(items[0]["trackId"] == tracks[1]);
  CHECK(items[0]["positionMs"] == 7);
  CHECK(items[1]["trackId"] == tracks[0]);

  // playedAt 不传就取当前时间，所以同一首歌可以记多次（流水表，不去重）。
  data(ctx.ptr, "history.record", json{{"trackId", tracks[0]}}.dump());
  CHECK(data(ctx.ptr, "history.list")["items"].size() == 3);
}

TEST_CASE("history.clear honours the before cutoff", "[ffi][history]") {
  TempDir dir;
  auto tracks = seedTracks(dir, {"A"});
  Ctx ctx;
  openCtx(ctx, dir);
  for (int64_t at : {1000, 2000, 3000}) {
    data(ctx.ptr, "history.record", json{{"trackId", tracks[0]}, {"playedAt", at}}.dump());
  }

  auto res = data(ctx.ptr, "history.clear", R"({"before":2500})");
  CHECK(res["removed"] == 2);
  CHECK(data(ctx.ptr, "history.list")["items"].size() == 1);

  CHECK(data(ctx.ptr, "history.clear")["removed"] == 1); // 不给 before = 全清
  CHECK(data(ctx.ptr, "history.list")["items"].empty());
}

TEST_CASE("history.record rejects unknown tracks", "[ffi][history]") {
  TempDir dir;
  Ctx ctx;
  openCtx(ctx, dir);

  CHECK(errorCode(ctx.ptr, "history.record", R"({"trackId":"ghost"})") == "not_found");
  CHECK(errorCode(ctx.ptr, "history.record", "{}") == "invalid_arg");
  CHECK(errorCode(ctx.ptr, "history.record",
                  R"({"trackId":"x","positionMs":-1})") == "invalid_arg");
}

TEST_CASE("playstate.get defaults to zero before anything is recorded", "[ffi][playstate]") {
  TempDir dir;
  auto tracks = seedTracks(dir, {"A"});
  Ctx ctx;
  openCtx(ctx, dir);

  auto state = data(ctx.ptr, "playstate.get", json{{"trackId", tracks[0]}}.dump());
  CHECK(state["positionMs"] == 0);
  CHECK(state["updatedAt"].is_null()); // null 用来区分"没播过"和"播过且停在 0"
}

TEST_CASE("playstate.set overwrites the stored position", "[ffi][playstate]") {
  TempDir dir;
  auto tracks = seedTracks(dir, {"A"});
  Ctx ctx;
  openCtx(ctx, dir);

  data(ctx.ptr, "playstate.set", json{{"trackId", tracks[0]}, {"positionMs", 42}}.dump());
  CHECK(data(ctx.ptr, "playstate.get", json{{"trackId", tracks[0]}}.dump())["positionMs"] == 42);

  data(ctx.ptr, "playstate.set", json{{"trackId", tracks[0]}, {"positionMs", 99}}.dump());
  auto state = data(ctx.ptr, "playstate.get", json{{"trackId", tracks[0]}}.dump());
  CHECK(state["positionMs"] == 99);
  CHECK(state["updatedAt"].get<int64_t>() > 0);

  CHECK(errorCode(ctx.ptr, "playstate.set", R"({"trackId":"ghost","positionMs":1})") ==
        "not_found");
}
