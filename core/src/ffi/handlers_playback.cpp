#include "handlers_playback.h"

#include <stdexcept>
#include <string>

#include "db/repo_changelog.h"
#include "db/repo_history.h"
#include "db/repo_tracks.h"
#include "db/track_identity.h"
#include "handlers_common.h"
#include "sync/change.h"
#include "sync/clock.h"

namespace yinxia::core::ffi {
namespace {

// playstate 同步日志的节流间隔（handlePlayStateSet 的注释）。
constexpr int64_t kPlayStateLogIntervalMs = 30 * 1000;

Json historyToJson(const db::HistoryRecord& h) {
  return Json{
      {"id", h.id},
      {"trackId", optToJson(h.trackId)},
      {"trackRef", optToJson(h.trackRef)},
      {"playedAt", h.playedAt},
      {"positionMs", h.positionMs},
      {"deviceId", h.deviceId},
  };
}

int64_t requireNonNegative(const Json& args, const char* key, int64_t fallback) {
  int64_t v = intOr(args, key, fallback);
  if (v < 0) {
    throw std::runtime_error(std::string("invalid_arg: ") + key + " must be >= 0");
  }
  return v;
}

} // namespace

Json handleHistoryRecord(CoreContext& ctx, const Json& args) {
  auto trackId = requireString(args, "trackId");
  // playedAt 允许前端覆盖（离线补记），缺省就是现在。
  int64_t playedAt = requireNonNegative(args, "playedAt", CoreContext::nowMs());
  int64_t positionMs = requireNonNegative(args, "positionMs", 0);
  auto& db = ctx.db();

  auto txn = db.begin();
  if (!db::getById(db, trackId)) {
    throw std::runtime_error("not_found: track " + trackId);
  }
  auto id = db::appendHistory(db, std::string_view(trackId), std::nullopt, playedAt, positionMs,
                              ctx.deviceId());
  // 同步用的一条日志行（sync/change.h 的 kEntityHistory）：历史本身不写
  // change_log，这条让别的设备也能收到「这首在这台放过」。payload 带 hint，
  // 接收方按身份找回自己的曲目；rev / updated_at 用 played_at，重推幂等。
  {
    auto trackRef = db::trackRefOf(db, trackId);
    Json payload{{"trackId", trackId},
                 {"trackRef", trackRef ? Json(*trackRef) : Json(nullptr)},
                 {"playedAt", playedAt},
                 {"positionMs", positionMs}};
    if (auto hint = db::trackHintOf(db, trackId)) payload["track"] = *hint;
    db::append(db, std::string(sync::kEntityHistory), "h-" + std::to_string(id),
               db::ChangeOp::kUpsert, playedAt, playedAt, ctx.deviceId(), payload);
  }
  txn.commit();
  return Json{{"ok", true}, {"id", id}};
}

Json handleHistoryList(CoreContext& ctx, const Json& args) {
  int64_t offset = 0;
  int64_t limit = 0;
  parsePaging(args, offset, limit);

  Json items = Json::array();
  for (const auto& h : db::listHistory(ctx.db(), offset, limit)) items.push_back(historyToJson(h));
  return Json{{"items", std::move(items)}};
}

Json handleHistoryClear(CoreContext& ctx, const Json& args) {
  std::optional<int64_t> before;
  if (args.is_object() && args.contains("before") && !args["before"].is_null()) {
    before = requireNonNegative(args, "before", 0);
  }
  auto& db = ctx.db();

  auto txn = db.begin();
  int64_t removed = db::clearHistory(db, before);
  txn.commit();
  return Json{{"ok", true}, {"removed", removed}};
}

Json handlePlayStateGet(CoreContext& ctx, const Json& args) {
  auto trackId = requireString(args, "trackId");
  auto state = db::getPlayState(ctx.db(), trackId);
  if (!state) {
    // 没记录 == 从头播。返回 not_found 会逼前端对每首没播过的歌做异常处理，
    // 这里直接给出等价的默认值，updatedAt 用 null 区分"真的播过且停在 0"。
    return Json{{"positionMs", 0}, {"updatedAt", nullptr}};
  }
  return Json{{"positionMs", state->positionMs},
              {"updatedAt", state->updatedAt},
              {"deviceId", state->deviceId}};
}

Json handlePlayStateSet(CoreContext& ctx, const Json& args) {
  auto trackId = requireString(args, "trackId");
  int64_t positionMs = requireNonNegative(args, "positionMs", 0);
  auto& db = ctx.db();

  auto txn = db.begin();
  if (!db::getById(db, trackId)) {
    throw std::runtime_error("not_found: track " + trackId);
  }
  const int64_t now = sync::nowMs(db);
  // 同步用的日志行（sync/change.h 的 kEntityPlayState）：进度每 5s 写一次，不能
  // 每次都成一条要推的变更——同一个设备 30s 内只记一条，接收方拿到的最多落后
  // 30s（requirements §8.3：差值 < 10s 时忽略，本来就不追这点精度）。
  auto existing = db::getPlayState(db, trackId);
  const bool throttled = existing.has_value() && existing->deviceId == ctx.deviceId() &&
                         now - existing->updatedAt < kPlayStateLogIntervalMs;
  db::savePlayState(db, trackId, positionMs, now, ctx.deviceId());
  if (!throttled) {
    auto trackRef = db::trackRefOf(db, trackId);
    Json payload{{"trackId", trackId},
                 {"trackRef", trackRef ? Json(*trackRef) : Json(nullptr)},
                 {"positionMs", positionMs}};
    if (auto hint = db::trackHintOf(db, trackId)) payload["track"] = *hint;
    db::append(db, std::string(sync::kEntityPlayState),
               trackRef ? *trackRef : "track-" + trackId, db::ChangeOp::kUpsert, now, now,
               ctx.deviceId(), payload);
  }
  txn.commit();
  return Json{{"ok", true}};
}

} // namespace yinxia::core::ffi
