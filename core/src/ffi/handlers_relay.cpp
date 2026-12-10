#include "handlers_relay.h"

#include <algorithm>
#include <optional>
#include <stdexcept>
#include <string>
#include <vector>

#include "db/repo_now_playing.h"
#include "db/track_identity.h"
#include "handlers_common.h"
#include "sync/clock.h"
#include "sync/mailbox.h"

namespace yinxia::core::ffi {
namespace {

constexpr int64_t kDefaultRatePermille = 1000;

// queueIds：null / 缺省 = 不动队列；给了就必须是非空字符串的数组。
std::optional<std::vector<std::string>> queueIdsArg(const Json& args) {
  if (!args.is_object()) return std::nullopt;
  auto it = args.find("queueIds");
  if (it == args.end() || it->is_null()) return std::nullopt;
  if (!it->is_array()) {
    throw std::runtime_error("invalid_arg: queueIds must be an array of strings");
  }
  std::vector<std::string> out;
  out.reserve(it->size());
  for (const auto& v : *it) {
    if (!v.is_string() || v.get<std::string>().empty()) {
      throw std::runtime_error("invalid_arg: queueIds must be an array of strings");
    }
    out.push_back(v.get<std::string>());
  }
  return out;
}

int64_t requireNonNegative(const Json& args, const char* key, int64_t fallback) {
  int64_t v = intOr(args, key, fallback);
  if (v < 0) {
    throw std::runtime_error(std::string("invalid_arg: ") + key + " must be >= 0");
  }
  return v;
}

bool peerHidden(db::Database& db, std::string_view deviceId) {
  auto st = db.prepare("SELECT hidden FROM sync_peers WHERE device_id = ?");
  st.bindText(1, deviceId);
  return st.step() && st.columnInt64(0) != 0;
}

} // namespace

using db::NowPlayingRecord;

Json handleNowPlayingSet(CoreContext& ctx, const Json& args) {
  const bool playing = requireBool(args, "playing");
  const auto trackId = optString(args, "trackId").value_or("");
  auto& db = ctx.db();
  const auto previous = db::getNowPlaying(db, ctx.deviceId());
  std::optional<NowPlayingRecord> rec;
  if (trackId.empty()) {
    // 「本机现在没在播库里的曲」（试听在线曲、队列清空）：不给曲目也行，只把原来
    // 那一行标成没在播放，曲目 / 进度 / 队列留着——别的设备看到的是「上次播放到」。
    if (playing) {
      throw std::runtime_error("invalid_arg: playing needs a trackId");
    }
    if (previous) {
      rec = *previous;
      rec->playing = false;
    }
  } else {
    auto hint = db::trackHintOf(db, trackId);
    // 曲目已经不在库里：行不动（还按上一次上报的算）。
    if (!hint) return Json{{"ok", false}, {"applied", false}};
    rec = NowPlayingRecord{};
    rec->deviceId = ctx.deviceId();
    rec->trackRef = db::trackRefOf(db, trackId).value_or("");
    rec->trackHint = *hint;
    rec->positionMs = requireNonNegative(args, "positionMs", 0);
    rec->playing = playing;
    rec->ratePermille = static_cast<int>(std::clamp<int64_t>(
        intOr(args, "ratePermille", previous ? previous->ratePermille : kDefaultRatePermille),
        100, 10000));
    rec->durationMs =
        requireNonNegative(args, "durationMs", previous ? previous->durationMs : 0);
    if (auto ids = queueIdsArg(args)) {
      for (const auto& id : *ids) {
        if (auto h = db::trackHintOf(db, id)) rec->queue.push_back(*h);
        if (rec->queue.size() >= db::kNowPlayingQueueMax) break;
      }
    } else if (previous) {
      rec->queue = previous->queue;
    }
  }
  // 本机从来没写过、这次也没有曲目：没有行可标。
  if (!rec) return Json{{"ok", true}, {"applied", false}};
  rec->capturedAt = sync::nowMs(db);
  auto txn = db.begin();
  db::upsertNowPlaying(db, *rec);
  txn.commit();
  return Json{{"ok", true}, {"applied", true}, {"capturedAt", rec->capturedAt}};
}

Json handleNowPlayingOwn(CoreContext& ctx, const Json& /*args*/) {
  auto rec = db::getNowPlaying(ctx.db(), ctx.deviceId());
  return Json{{"record", rec ? db::nowPlayingToJson(*rec) : Json(nullptr)}};
}

Json handleNowPlayingMerge(CoreContext& ctx, const Json& args) {
  const auto deviceId = requireString(args, "deviceId");
  const auto name = optString(args, "name").value_or("");
  const Json* raw = nullptr;
  if (args.is_object()) {
    auto it = args.find("record");
    if (it != args.end() && !it->is_null()) raw = &*it;
  }
  auto parsed = raw ? db::nowPlayingFromJson(*raw, db::kNowPlayingQueueMax) : std::nullopt;
  auto& db = ctx.db();

  bool applied = false;
  auto txn = db.begin();
  if (deviceId != ctx.deviceId()) {
    if (!parsed) {
      // 那台设备没有在上报（卡片里没有 nowPlaying，或者形状不认识）。
      applied = db::deleteNowPlaying(db, deviceId) > 0;
    } else if (auto existing = db::getNowPlaying(db, deviceId);
               !existing || parsed->capturedAt >= existing->capturedAt) {
      parsed->deviceId = deviceId;
      parsed->name = name.empty() && existing ? existing->name : name;
      db::upsertNowPlaying(db, *parsed);
      applied = true;
    }
  }
  txn.commit();
  return Json{{"ok", true}, {"applied", applied}};
}

Json handleNowPlayingList(CoreContext& ctx, const Json& /*args*/) {
  auto& db = ctx.db();
  const auto retired = sync::retiredDeviceIds(db);
  Json items = Json::array();
  for (const auto& r : db::listNowPlaying(db)) {
    if (std::find(retired.begin(), retired.end(), r.deviceId) != retired.end()) continue;
    Json item = db::nowPlayingToJson(r);
    item["deviceId"] = r.deviceId;
    item["mine"] = r.deviceId == ctx.deviceId();
    item["hidden"] = peerHidden(db, r.deviceId);
    item["name"] = r.name;
    auto trackId = db::resolveTrack(db, r.trackHint);
    item["trackId"] = trackId ? Json(*trackId) : Json(nullptr);
    items.push_back(std::move(item));
  }
  return Json{{"now", sync::peekNowMs(db)}, {"items", std::move(items)}};
}

Json handleNowPlayingResolve(CoreContext& ctx, const Json& args) {
  const auto deviceId = requireString(args, "deviceId");
  auto& db = ctx.db();
  auto rec = db::getNowPlaying(db, deviceId);
  std::optional<std::string> current;
  Json ids = Json::array();
  if (rec) {
    current = db::resolveTrack(db, rec->trackHint);
    for (const auto& hint : rec->queue) {
      if (auto id = db::resolveTrack(db, hint)) ids.push_back(*id);
    }
    // 当前曲排在队首：队列里对不上（本机没有这首，或者解析成了别的行）时由当前曲打头。
    if (current) {
      Json fixed = Json::array();
      fixed.push_back(*current);
      for (auto it = ids.begin(); it != ids.end(); ++it) {
        if (*it != Json(*current)) fixed.push_back(*it);
      }
      ids = std::move(fixed);
    }
  }
  return Json{{"trackId", current ? Json(*current) : Json(nullptr)}, {"queueIds", std::move(ids)}};
}

} // namespace yinxia::core::ffi
