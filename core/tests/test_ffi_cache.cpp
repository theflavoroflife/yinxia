// design.md §19.8.3：缓存元数据、LRU 淘汰与钉住接口走 yx_call 验证。
#include "ffi_test_util.h"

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
