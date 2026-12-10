#include "sync/clock.h"

#include <algorithm>
#include <chrono>
#include <cstdlib>

#include "db/repo_meta.h"

namespace yinxia::sync {
namespace {

int64_t systemNowMs() {
  return std::chrono::duration_cast<std::chrono::milliseconds>(
             std::chrono::system_clock::now().time_since_epoch())
      .count();
}

int64_t floorOf(db::Database& db) {
  const auto v = db::getMeta(db, kMetaClockFloor);
  if (!v) return 0;
  char* end = nullptr;
  const long long parsed = std::strtoll(v->c_str(), &end, 10);
  return (end == v->c_str() || parsed < 0) ? 0 : static_cast<int64_t>(parsed);
}

} // namespace

int64_t nowMs(db::Database& db) {
  const int64_t now = std::max(systemNowMs(), floorOf(db) + 1);
  db::setMeta(db, kMetaClockFloor, std::to_string(now));
  return now;
}

int64_t peekNowMs(db::Database& db) {
  return std::max(systemNowMs(), floorOf(db));
}

void observe(db::Database& db, int64_t remoteUpdatedAt) {
  if (remoteUpdatedAt <= 0) return;
  const int64_t candidate = std::min(remoteUpdatedAt, systemNowMs() + kFutureToleranceMs);
  const int64_t floor = floorOf(db);
  if (candidate > floor) db::setMeta(db, kMetaClockFloor, std::to_string(candidate));
}

} // namespace yinxia::sync
