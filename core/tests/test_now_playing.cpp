// 覆盖 nowplaying.*（design.md §21.3）和 now_playing 表（迁移 009）：
//   1) nowplaying.set 改写本机那一行：队列给了就重建（本机没有的曲目不进、最多 20 个）、
//      没给沿用原来那份；曲目已经不在库里时 ok=false、行不动；参数不对报 invalid_arg；
//      不给曲目时只把原来那一行标成「没在播」；
//   2) nowplaying.merge：落别的设备的行、比已有行旧的卡片不采纳、卡片里没有记录就删行、
//      本机自己的行不被卡片覆盖；
//   3) nowplaying.list：mine / hidden / trackId，换下来的旧设备 id 不出现；
//   4) nowplaying.resolve：记录和它的队列对到本机库的曲目 id，当前曲排第一；
//   5) 两台设备经 device.yxs 往返；换同步库清掉接力行。
//
// 注意：TEST_CASE 名字一律 ASCII（design.md §16.7 第 4 条踩坑记录）。
#include "ffi_test_util.h"

#include <string>

#include "sync/crypto.h"
#include "util/base64.h"

using namespace yxtest;

namespace {

std::string testKeyBase64() {
  yinxia::sync::SyncKey k{};
  for (size_t i = 0; i < k.size(); ++i) k[i] = static_cast<unsigned char>(i * 7 + 3);
  return yinxia::util::base64Encode(
      std::string_view(reinterpret_cast<const char*>(k.data()), k.size()));
}

void joinLibrary(yx_ctx* ctx, const std::string& libraryId = "lib-1") {
  data(ctx, "sync.key.set",
       json{{"key", testKeyBase64()}, {"libraryId", libraryId}}.dump());
}

std::string deviceIdOf(yx_ctx* ctx) { return data(ctx, "sync.status")["deviceId"]; }

json hintOf(const std::string& title) {
  return json{{"title", title},
              {"artist", "Artist"},
              {"album", "Album"},
              {"albumArtist", "Artist"},
              {"durationMs", 1000}};
}

// 别的设备的卡片里可能有的那种记录。
json peerRecord(int64_t capturedAt, const std::string& title = "A") {
  return json{{"track", hintOf(title)},
              {"positionMs", 300},
              {"playing", true},
              {"ratePermille", 1500},
              {"durationMs", 1000},
              {"capturedAt", capturedAt},
              {"queue", json::array({hintOf(title), hintOf("B")})}};
}

json own(yx_ctx* ctx) { return data(ctx, "nowplaying.own")["record"]; }

json listItems(yx_ctx* ctx) { return data(ctx, "nowplaying.list")["items"]; }

} // namespace

TEST_CASE("nowplaying.set rewrites the own row and rebuilds the queue only when given",
          "[relay]") {
  TempDir dir;
  const auto ids = seedTracks(dir, {"A", "B", "C"});
  Ctx ctx;
  openCtx(ctx, dir);

  CHECK(own(ctx.ptr).is_null());

  const auto first = data(ctx.ptr, "nowplaying.set",
                          json{{"trackId", ids[0]},
                               {"positionMs", 1234},
                               {"playing", true},
                               {"ratePermille", 1500},
                               {"durationMs", 200000},
                               {"queueIds", json::array({ids[0], ids[1], "gone", ids[2]})}}
                              .dump());
  REQUIRE(first["ok"] == true);
  const int64_t capturedAt = first["capturedAt"];
  CHECK(capturedAt > 0);

  auto rec = own(ctx.ptr);
  REQUIRE(rec.is_object());
  CHECK(rec["track"]["title"] == "A");
  CHECK(rec["positionMs"] == 1234);
  CHECK(rec["playing"] == true);
  CHECK(rec["ratePermille"] == 1500);
  CHECK(rec["durationMs"] == 200000);
  CHECK(rec["capturedAt"] == capturedAt);
  // 本机已经没有的曲目不进队列。
  CHECK(rec["queue"].size() == 3);
  CHECK(rec["queue"][0]["title"] == "A");
  CHECK(rec["queue"][2]["title"] == "C");

  // 没给 queueIds：沿用原来那份队列，其余字段照新的写。
  data(ctx.ptr, "nowplaying.set",
       json{{"trackId", ids[0]}, {"positionMs", 5678}, {"playing", false}}.dump());
  rec = own(ctx.ptr);
  CHECK(rec["positionMs"] == 5678);
  CHECK(rec["playing"] == false);
  CHECK(rec["ratePermille"] == 1500); // 没给就沿用上一次的
  CHECK(rec["queue"].size() == 3);

  // 队列最多 20 个。
  json many = json::array();
  for (int i = 0; i < 25; ++i) many.push_back(ids[i % 3]);
  data(ctx.ptr, "nowplaying.set",
       json{{"trackId", ids[0]}, {"positionMs", 0}, {"playing", true}, {"queueIds", many}}.dump());
  CHECK(own(ctx.ptr)["queue"].size() == 20);

  // 没给曲目、也没在播放（试听在线曲、队列清空）：原来那一行只标成「没在播」，
  // 曲目 / 进度 / 队列留着。给「正在播放」却不给曲目是参数不对。
  const auto idle = data(ctx.ptr, "nowplaying.set", json{{"playing", false}}.dump());
  CHECK(idle["ok"] == true);
  CHECK(idle["applied"] == true);
  rec = own(ctx.ptr);
  CHECK(rec["playing"] == false);
  CHECK(rec["track"]["title"] == "A");
  CHECK(rec["queue"].size() == 20);
  CHECK(errorCode(ctx.ptr, "nowplaying.set", json{{"playing", true}}.dump()) == "invalid_arg");
}

TEST_CASE("nowplaying.set leaves the row alone when the track is gone or arguments are bad",
          "[relay]") {
  TempDir dir;
  const auto ids = seedTracks(dir, {"A"});
  Ctx ctx;
  openCtx(ctx, dir);
  // 本机还没有行：标「没在播」没有东西可标，不算错。
  const auto nothing = data(ctx.ptr, "nowplaying.set", json{{"playing", false}}.dump());
  CHECK(nothing["ok"] == true);
  CHECK(nothing["applied"] == false);
  CHECK(own(ctx.ptr).is_null());

  data(ctx.ptr, "nowplaying.set",
       json{{"trackId", ids[0]}, {"positionMs", 100}, {"playing", true}}.dump());

  auto gone = data(ctx.ptr, "nowplaying.set",
                   json{{"trackId", "no-such-track"}, {"positionMs", 0}, {"playing", false}}.dump());
  CHECK(gone["ok"] == false);
  CHECK(own(ctx.ptr)["positionMs"] == 100);
  CHECK(own(ctx.ptr)["playing"] == true);

  CHECK(errorCode(ctx.ptr, "nowplaying.set",
                  json{{"trackId", ids[0]}, {"positionMs", -1}, {"playing", true}}.dump()) ==
        "invalid_arg");
  CHECK(errorCode(ctx.ptr, "nowplaying.set",
                  json{{"trackId", ids[0]}, {"positionMs", 0}}.dump()) == "invalid_arg");
  CHECK(errorCode(ctx.ptr, "nowplaying.set",
                  json{{"trackId", ids[0]},
                       {"positionMs", 0},
                       {"playing", true},
                       {"queueIds", "not-an-array"}}
                          .dump()) == "invalid_arg");
}

TEST_CASE("nowplaying.merge stores peer records, ignores older cards and never touches the own row",
          "[relay]") {
  TempDir dir;
  const auto ids = seedTracks(dir, {"A", "B"});
  Ctx ctx;
  openCtx(ctx, dir);
  const auto me = deviceIdOf(ctx.ptr);
  data(ctx.ptr, "nowplaying.set",
       json{{"trackId", ids[1]}, {"positionMs", 10}, {"playing", false}}.dump());

  auto merged = data(ctx.ptr, "nowplaying.merge",
                     json{{"deviceId", "dev-b"}, {"name", "手机"}, {"record", peerRecord(2000)}}.dump());
  CHECK(merged["applied"] == true);

  // 比已有的行旧的卡片：不采纳，行不变。
  merged = data(ctx.ptr, "nowplaying.merge",
                json{{"deviceId", "dev-b"}, {"name", "手机"}, {"record", peerRecord(1000, "B")}}.dump());
  CHECK(merged["applied"] == false);
  auto items = listItems(ctx.ptr);
  REQUIRE(items.size() == 2);
  auto peer = items[0]["deviceId"] == "dev-b" ? items[0] : items[1];
  CHECK(peer["track"]["title"] == "A");
  CHECK(peer["capturedAt"] == 2000);
  CHECK(peer["name"] == "手机");
  CHECK(peer["mine"] == false);
  CHECK(peer["hidden"] == false);
  CHECK(peer["trackId"] == ids[0]);

  // 卡片里没有记录 = 那台设备不再上报：删行。没给名字时沿用台账里已有的名字。
  merged = data(ctx.ptr, "nowplaying.merge", json{{"deviceId", "dev-b"}}.dump());
  CHECK(merged["applied"] == true);
  CHECK(listItems(ctx.ptr).size() == 1);
  merged = data(ctx.ptr, "nowplaying.merge", json{{"deviceId", "dev-b"}}.dump());
  CHECK(merged["applied"] == false);

  // 记录里没有曲目 hint：形状不认识，同样当它没有在上报。
  data(ctx.ptr, "nowplaying.merge",
       json{{"deviceId", "dev-c"}, {"record", json{{"positionMs", 5}}}}.dump());
  CHECK(listItems(ctx.ptr).size() == 1);

  // 本机自己的行只由 nowplaying.set 写：拿本机的设备 id 来 merge 什么都不做。
  merged = data(ctx.ptr, "nowplaying.merge",
                json{{"deviceId", me}, {"record", peerRecord(9000, "A")}}.dump());
  CHECK(merged["applied"] == false);
  CHECK(own(ctx.ptr)["track"]["title"] == "B");

  CHECK(errorCode(ctx.ptr, "nowplaying.merge", json{}.dump()) == "invalid_arg");
}

TEST_CASE("nowplaying.list marks hidden peers and drops retired device ids", "[relay]") {
  TempDir dir;
  const auto ids = seedTracks(dir, {"A"});
  Ctx ctx;
  openCtx(ctx, dir);
  data(ctx.ptr, "nowplaying.set",
       json{{"trackId", ids[0]}, {"positionMs", 0}, {"playing", true}}.dump());
  data(ctx.ptr, "nowplaying.merge",
       json{{"deviceId", "dev-b"}, {"name", "手机"}, {"record", peerRecord(2000)}}.dump());
  data(ctx.ptr, "sync.peers.touch", json{{"deviceId", "dev-b"}, {"name", "手机"}}.dump());
  data(ctx.ptr, "sync.peers.hide", json{{"deviceId", "dev-b"}, {"hidden", true}}.dump());

  const auto listed = data(ctx.ptr, "nowplaying.list");
  CHECK(listed["now"].get<int64_t>() > 0);
  const auto items = listed["items"];
  REQUIRE(items.size() == 2);
  auto mine = items[0]["mine"] == true ? items[0] : items[1];
  auto peer = items[0]["mine"] == true ? items[1] : items[0];
  CHECK(mine["deviceId"] == deviceIdOf(ctx.ptr));
  CHECK(mine["trackId"] == ids[0]);
  CHECK(peer["hidden"] == true);

  // 换设备 id：旧身份的那一行删掉，之后只报新身份。
  const auto rotated = data(ctx.ptr, "sync.rotateDeviceId");
  CHECK(listItems(ctx.ptr).size() == 1);
  data(ctx.ptr, "nowplaying.set",
       json{{"trackId", ids[0]}, {"positionMs", 0}, {"playing", true}}.dump());
  const auto after = listItems(ctx.ptr);
  REQUIRE(after.size() == 2);
  bool sawOld = false, sawNew = false;
  for (const auto& item : after) {
    if (item["deviceId"] == rotated["previous"]) sawOld = true;
    if (item["deviceId"] == rotated["deviceId"] && item["mine"] == true) sawNew = true;
  }
  CHECK(sawOld == false);
  CHECK(sawNew == true);
}

TEST_CASE("nowplaying.resolve maps a record and its queue onto local track ids", "[relay]") {
  TempDir dir;
  const auto ids = seedTracks(dir, {"A", "B", "C"});
  Ctx ctx;
  openCtx(ctx, dir);

  auto resolved = data(ctx.ptr, "nowplaying.resolve", json{{"deviceId", "nobody"}}.dump());
  CHECK(resolved["trackId"].is_null());
  CHECK(resolved["queueIds"].size() == 0);

  json record = peerRecord(2000);
  record["queue"] = json::array({hintOf("A"), hintOf("X"), hintOf("C"), hintOf("A")});
  data(ctx.ptr, "nowplaying.merge", json{{"deviceId", "dev-b"}, {"record", record}}.dump());
  resolved = data(ctx.ptr, "nowplaying.resolve", json{{"deviceId", "dev-b"}}.dump());
  CHECK(resolved["trackId"] == ids[0]);
  // 本机对不上的丢掉；当前曲排第一、不重复。
  CHECK(resolved["queueIds"] == json::array({ids[0], ids[2]}));

  // 记录里的当前曲本机没有：整条都不能接力，即使队列里还有对得上的。
  record["track"] = hintOf("X");
  record["capturedAt"] = 3000;
  data(ctx.ptr, "nowplaying.merge", json{{"deviceId", "dev-b"}, {"record", record}}.dump());
  resolved = data(ctx.ptr, "nowplaying.resolve", json{{"deviceId", "dev-b"}}.dump());
  CHECK(resolved["trackId"].is_null());

  CHECK(errorCode(ctx.ptr, "nowplaying.resolve", json{}.dump()) == "invalid_arg");
}

TEST_CASE("relay records travel in device.yxs and a library change clears them", "[relay]") {
  TempDir dirA, dirB;
  // 两边各建一份同样的曲目：id 不同，靠曲目身份（标题 / 艺术家 / 专辑 / 时长）对上。
  const auto idsA = seedTracks(dirA, {"A", "B"});
  seedTracks(dirB, {"A", "B"});
  Ctx a, b;
  openCtx(a, dirA);
  openCtx(b, dirB);
  joinLibrary(a.ptr);
  joinLibrary(b.ptr);
  const auto devA = deviceIdOf(a.ptr);
  const auto devB = deviceIdOf(b.ptr);
  REQUIRE(devA != devB);

  // a 在播；每轮发布把自己的记录写进 device.yxs。
  data(a.ptr, "nowplaying.set",
       json{{"trackId", idsA[0]}, {"positionMs", 4321}, {"playing", true}}.dump());
  const json ownA = own(a.ptr);
  REQUIRE(ownA["track"]["title"] == "A");
  const auto sealed = data(a.ptr, "sync.mailbox.sealMeta",
                           json{{"name", "device.yxs"},
                                {"body",
                                 json{{"name", "电脑"},
                                      {"platform", "windows"},
                                      {"lastSeenAt", 1},
                                      {"app", "test"},
                                      {"nowPlaying", ownA}}}}
                               .dump());

  // b 读 a 的卡片，把记录落进自己的库。
  const auto opened = data(b.ptr, "sync.mailbox.openMeta",
                           json{{"author", devA},
                                {"name", "device.yxs"},
                                {"data", sealed["data"]}}
                               .dump());
  const auto& body = opened["body"];
  CHECK(body["name"] == "电脑");
  const auto merged = data(b.ptr, "nowplaying.merge",
                           json{{"deviceId", devA},
                                {"name", body["name"]},
                                {"record", body["nowPlaying"]}}
                               .dump());
  CHECK(merged["applied"] == true);
  const auto items = listItems(b.ptr);
  REQUIRE(items.size() == 1);
  CHECK(items[0]["deviceId"] == devA);
  CHECK(items[0]["mine"] == false);
  CHECK(items[0]["name"] == "电脑");
  CHECK(items[0]["positionMs"] == 4321);
  CHECK(items[0]["trackId"].is_string());
  const auto resolved = data(b.ptr, "nowplaying.resolve", json{{"deviceId", devA}}.dump());
  CHECK(resolved["trackId"] == items[0]["trackId"]);

  // 换了同步库：旧库的接力行不再有意义。
  joinLibrary(b.ptr, "lib-2");
  CHECK(listItems(b.ptr).size() == 0);
}
