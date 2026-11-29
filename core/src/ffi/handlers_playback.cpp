#include "handlers_playback.h"

#include <stdexcept>
#include <string>

#include "db/repo_history.h"
#include "db/repo_tracks.h"
#include "handlers_common.h"

namespace yinxia::core::ffi {
namespace {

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
  db::savePlayState(db, trackId, positionMs, CoreContext::nowMs(), ctx.deviceId());
  txn.commit();
  return Json{{"ok", true}};
}

} // namespace yinxia::core::ffi
