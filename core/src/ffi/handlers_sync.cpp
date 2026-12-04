#include "handlers_sync.h"

#include <stdexcept>
#include <string>
#include <vector>

#include "handlers_common.h"
#include "sync/apply.h"
#include "sync/mailbox.h"
#include "sync/pull.h"

namespace yinxia::core::ffi {
namespace {

int64_t requireLimit(const Json& args) {
  int64_t limit = intOr(args, "limit", kMaxLimit);
  if (limit <= 0 || limit > kMaxLimit) {
    throw std::runtime_error("invalid_arg: limit must be in [1, " + std::to_string(kMaxLimit) + "]");
  }
  return limit;
}

std::vector<std::string> entitiesArg(const Json& args) {
  std::vector<std::string> out;
  if (!args.is_object()) return out;
  auto it = args.find("entities");
  if (it == args.end() || it->is_null()) return out;
  if (!it->is_array()) throw std::runtime_error("invalid_arg: entities must be an array of strings");
  for (const auto& v : *it) {
    if (!v.is_string() || v.get<std::string>().empty()) {
      throw std::runtime_error("invalid_arg: entities must be an array of strings");
    }
    out.push_back(v.get<std::string>());
  }
  return out;
}

Json outcomeToJson(const sync::ApplyOutcome& o) {
  Json j{{"index", o.index}, {"entityId", o.entityId}, {"status", sync::toString(o.status)}};
  if (o.status == sync::ApplyStatus::kFailed) j["error"] = o.error;
  return j;
}

} // namespace

Json handleSyncChanges(CoreContext& ctx, const Json& args) {
  int64_t afterSeq = optInt(args, "afterSeq").value_or(sync::getPushCursor(ctx.db()));
  if (afterSeq < 0) throw std::runtime_error("invalid_arg: afterSeq must be >= 0");
  auto exclude = optString(args, "excludeDevice");
  auto pulled = sync::pullChanges(ctx.db(), afterSeq, requireLimit(args), entitiesArg(args),
                                  exclude ? std::string_view(*exclude) : std::string_view{});
  Json changes = Json::array();
  for (const auto& c : pulled.changes) changes.push_back(sync::changeToJson(c));
  return Json{{"changes", std::move(changes)},
              {"nextSeq", pulled.nextSeq},
              {"latestSeq", pulled.latestSeq}};
}

Json handleSyncApply(CoreContext& ctx, const Json& args) {
  if (!args.is_object() || !args.contains("changes") || !args.at("changes").is_array()) {
    throw std::runtime_error("invalid_arg: changes must be an array");
  }
  std::vector<sync::Change> changes;
  for (const auto& j : args.at("changes")) changes.push_back(sync::changeFromJson(j));

  sync::ApplyOptions opts;
  if (auto cursor = optInt(args, "cursor")) opts.pullCursor = *cursor;
  opts.requireComplete = boolOr(args, "requireComplete", false);
  // echo = 当服务器用（design.md §8.1「任一桌面端可临时充当 hub」）：赢了
  // 的变更转发进本机 change_log。普通客户端别开——会把拉下来的变更推回去。
  opts.echoToLog = boolOr(args, "echo", false);
  // 当 hub 用就是服务器语义（解析不出曲目也要转发、算 applied）。
  opts.serverMode = opts.echoToLog;

  auto report = sync::applyChanges(ctx.db(), changes, opts);
  Json results = Json::array();
  for (const auto& o : report.outcomes) results.push_back(outcomeToJson(o));
  return Json{{"applied", report.applied},
              {"stale", report.stale},
              {"duplicate", report.duplicate},
              {"unresolved", report.unresolved},
              {"failed", report.failed},
              {"results", std::move(results)},
              {"cursor", sync::getPullCursor(ctx.db())}};
}

Json handleSyncMarkPushed(CoreContext& ctx, const Json& args) {
  int64_t seq = requireInt(args, "seq");
  if (seq < 0) throw std::runtime_error("invalid_arg: seq must be >= 0");
  auto txn = ctx.db().begin();
  sync::setPushCursor(ctx.db(), seq);
  txn.commit();
  return Json{{"ok", true}, {"pushCursor", seq}};
}

Json handleSyncStatus(CoreContext& ctx, const Json& /*args*/) {
  // hasKey / libraryId / retiredDeviceIds 给投递箱同步的设置页用（§19.10.8）。
  Json retired = Json::array();
  for (const auto& id : sync::retiredDeviceIds(ctx.db())) retired.push_back(id);
  return Json{{"deviceId", ctx.deviceId()},
              {"latestSeq", sync::latestSeq(ctx.db())},
              {"pushCursor", sync::getPushCursor(ctx.db())},
              {"pullCursor", sync::getPullCursor(ctx.db())},
              {"pending", sync::pendingCount(ctx.db())},
              {"hasKey", ctx.hasSyncKey()},
              {"libraryId", ctx.syncLibraryId()},
              {"retiredDeviceIds", std::move(retired)}};
}

Json handleSyncRetryPending(CoreContext& ctx, const Json& /*args*/) {
  int64_t resolved = sync::retryPending(ctx.db());
  return Json{{"resolved", resolved}, {"pending", sync::pendingCount(ctx.db())}};
}

Json handleSyncReset(CoreContext& ctx, const Json& /*args*/) {
  sync::resetSyncState(ctx.db());
  return Json{{"ok", true}};
}

} // namespace yinxia::core::ffi
