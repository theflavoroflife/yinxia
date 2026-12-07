// design.md §19.8.3：缓存元数据、LRU 淘汰与钉住接口走 yx_call 验证。
#include "ffi_test_util.h"

#include <chrono>

using namespace yxtest;

TEST_CASE("cache.put evicts least recently used entries and preserves pinned entries", "[ffi][cache]") {
  TempDir dir;
  const auto ids = seedTracks(dir, {"one", "two", "three"});
  Ctx ctx;
  openCtx(ctx, dir);

  auto first = data(ctx.ptr, "cache.put", json{{"trackId", ids[0]}, {"file", "one.mp3"},
      {"size", 100}, {"srcMtime", 10}, {"maxBytes", 150}}.dump());
  CHECK(first["stored"] == true);
  auto second = data(ctx.ptr, "cache.put", json{{"trackId", ids[1]}, {"file", "two.mp3"},
      {"size", 100}, {"srcMtime", 10}, {"maxBytes", 150}}.dump());
  CHECK(second["stored"] == true);
  REQUIRE(second["evicted"].size() == 1);
  CHECK(second["evicted"][0]["trackId"] == ids[0]);

  auto pinned = data(ctx.ptr, "cache.put", json{{"trackId", ids[2]}, {"file", "three.mp3"},
      {"size", 100}, {"srcMtime", 10}, {"maxBytes", 150}, {"pinned", true}}.dump());
  CHECK(pinned["stored"] == true);
  REQUIRE(pinned["evicted"].size() == 1);
  CHECK(pinned["evicted"][0]["trackId"] == ids[1]);
  auto noRoom = data(ctx.ptr, "cache.put", json{{"trackId", ids[0]}, {"file", "one.mp3"},
      {"size", 100}, {"srcMtime", 10}, {"maxBytes", 150}}.dump());
  CHECK(noRoom["stored"] == false);
  CHECK(data(ctx.ptr, "cache.stats")["bytes"] == 100);
  CHECK(data(ctx.ptr, "cache.list")["items"][0]["pinned"] == true);

  data(ctx.ptr, "cache.pin", json{{"trackIds", json::array({ids[2]})}, {"pinned", false}}.dump());
  auto cleared = data(ctx.ptr, "cache.clearUnpinned");
  CHECK(cleared["files"].size() == 1);
  CHECK(data(ctx.ptr, "cache.stats")["count"] == 0);
  data(ctx.ptr, "cache.put", json{{"trackId", ids[0]}, {"file", "one.mp3"},
      {"size", 80}, {"srcMtime", 10}, {"maxBytes", 200}, {"pinned", true}}.dump());
  data(ctx.ptr, "cache.put", json{{"trackId", ids[1]}, {"file", "two.mp3"},
      {"size", 80}, {"srcMtime", 10}, {"maxBytes", 200}}.dump());
  auto trimmed = data(ctx.ptr, "cache.trim", json{{"maxBytes", 0}}.dump());
  REQUIRE(trimmed["files"].size() == 1);
  CHECK(trimmed["files"][0]["trackId"] == ids[1]);
  CHECK(trimmed["stats"]["bytes"] == 80); // 钉住缓存允许暂时超过上限。
  data(ctx.ptr, "cache.pin", json{{"trackIds", json::array({ids[0]})}, {"pinned", false}}.dump());
  trimmed = data(ctx.ptr, "cache.trim", json{{"maxBytes", 0}}.dump());
  CHECK(trimmed["files"].size() == 1);
  CHECK(trimmed["stats"]["bytes"] == 0);
  CHECK(errorCode(ctx.ptr, "cache.put", json{{"trackId", ids[0]}, {"file", "../escape.mp3"},
      {"size", 1}, {"srcMtime", 1}, {"maxBytes", 10}}.dump()) == "invalid_arg");
}

// 一小时以后的时间戳：比任何一次真实访问都新，下面的用例拿它把「新条目不比旧条目旧」
// 这个性质固定下来，不用去撞同一毫秒。
inline int64_t oneHourLater() {
  return std::chrono::duration_cast<std::chrono::milliseconds>(
      std::chrono::system_clock::now().time_since_epoch()).count() + 3600000;
}

// 绕开 FFI 直接写一行缓存索引（调用时机必须在 openCtx 之前，理由同 seedTracks）。
inline void seedCacheRow(const TempDir& dir, const std::string& trackId, const std::string& file,
                         int64_t lastUsedAt) {
  using namespace yinxia::db;
  Database db = Database::open(dir.dbPath());
  auto st = db.prepare("INSERT INTO track_cache(track_id,file,size,src_mtime,cached_at,"
                       "last_used_at,pinned) VALUES(?,?,?,?,?,?,0)");
  st.bindText(1, trackId); st.bindText(2, file);
  st.bindInt64(3, 100); st.bindInt64(4, 10);
  st.bindInt64(5, lastUsedAt); st.bindInt64(6, lastUsedAt);
  st.step();
}

TEST_CASE("cache.put stamps the new entry newer than every existing one so it is never the "
          "eviction victim", "[ffi][cache]") {
  // last_used_at 以前直接取 nowMs：新放进来的那条只要和已有的某条时间戳相同，淘汰就只能按
  // track_id 兜底排序，可能把刚放进去的这条淘汰掉（stored=false）。CI 上同一毫秒里连着两次
  // put 时偶发过（2026-12-07）。
  TempDir dir;
  const auto ids = seedTracks(dir, {"one", "two"});
  const int64_t future = oneHourLater();
  seedCacheRow(dir, ids[0], "one.mp3", future);
  Ctx ctx;
  openCtx(ctx, dir);

  auto second = data(ctx.ptr, "cache.put", json{{"trackId", ids[1]}, {"file", "two.mp3"},
      {"size", 100}, {"srcMtime", 10}, {"maxBytes", 150}}.dump());
  CHECK(second["stored"] == true);
  REQUIRE(second["evicted"].size() == 1);
  CHECK(second["evicted"][0]["trackId"] == ids[0]);
  auto rows = data(ctx.ptr, "cache.list", json{{"trackId", ids[1]}}.dump())["items"];
  REQUIRE(rows.size() == 1);
  CHECK(rows[0]["lastUsedAt"].get<int64_t>() > future);
}

TEST_CASE("cache.touch moves the entry ahead of every other entry", "[ffi][cache]") {
  TempDir dir;
  const auto ids = seedTracks(dir, {"one", "two"});
  const int64_t future = oneHourLater();
  seedCacheRow(dir, ids[0], "one.mp3", future + 10);  // one 是最近用过的
  seedCacheRow(dir, ids[1], "two.mp3", future);
  Ctx ctx;
  openCtx(ctx, dir);

  CHECK(data(ctx.ptr, "cache.touch", json{{"trackId", ids[1]}}.dump())["touched"] == true);
  auto items = data(ctx.ptr, "cache.list")["items"];
  REQUIRE(items.size() == 2);
  CHECK(items[0]["trackId"] == ids[1]);  // cache.list 按最近使用倒序
  CHECK(items[0]["lastUsedAt"].get<int64_t>() > future + 10);
}
