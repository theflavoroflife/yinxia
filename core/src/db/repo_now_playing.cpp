#include "db/repo_now_playing.h"

#include <algorithm>

namespace yinxia::db {
namespace {

constexpr const char* kColumns =
    "device_id, name, track_ref, track_hint, position_ms, playing, rate_permille, duration_ms, "
    "captured_at, queue";

Json parseJson(std::string_view raw) {
  try {
    return Json::parse(raw);
  } catch (const Json::exception&) {
  }
  return Json(nullptr);
}

// hint / 队列只是接力的附加信息，坏了（或不是要的形状）当没有：不值得为它们让
// 整行读不出来。
Json parseObject(std::string_view raw) {
  Json j = parseJson(raw);
  return j.is_object() ? std::move(j) : Json::object();
}

std::vector<Json> parseHints(std::string_view raw) {
  std::vector<Json> out;
  Json arr = parseJson(raw);
  if (!arr.is_array()) return out;
  for (const auto& v : arr) {
    if (v.is_object()) out.push_back(v);
  }
  return out;
}

std::string dumpHints(const std::vector<Json>& hints) {
  Json arr = Json::array();
  for (const auto& hint : hints) arr.push_back(hint);
  return dumpJson(arr);
}

NowPlayingRecord rowToRecord(const Statement& st) {
  NowPlayingRecord r;
  r.deviceId = st.columnText(0);
  r.name = st.columnText(1);
  r.trackRef = st.columnText(2);
  r.trackHint = parseObject(st.columnText(3));
  r.positionMs = st.columnInt64(4);
  r.playing = st.columnInt64(5) != 0;
  r.ratePermille = static_cast<int>(st.columnInt64(6));
  r.durationMs = st.columnInt64(7);
  r.capturedAt = st.columnInt64(8);
  r.queue = parseHints(st.columnText(9));
  return r;
}

int64_t intOr(const Json& j, const char* key, int64_t fallback) {
  auto it = j.find(key);
  if (it == j.end() || !it->is_number_integer()) return fallback;
  return it->get<int64_t>();
}

bool boolOr(const Json& j, const char* key, bool fallback) {
  auto it = j.find(key);
  if (it == j.end() || !it->is_boolean()) return fallback;
  return it->get<bool>();
}

std::string stringOr(const Json& j, const char* key) {
  auto it = j.find(key);
  if (it == j.end() || !it->is_string()) return {};
  return it->get<std::string>();
}

} // namespace

Json nowPlayingToJson(const NowPlayingRecord& r) {
  Json queue = Json::array();
  for (const auto& hint : r.queue) queue.push_back(hint);
  return Json{{"track", r.trackHint},
              {"trackRef", r.trackRef},
              {"positionMs", r.positionMs},
              {"playing", r.playing},
              {"ratePermille", r.ratePermille},
              {"durationMs", r.durationMs},
              {"capturedAt", r.capturedAt},
              {"queue", std::move(queue)}};
}

std::optional<NowPlayingRecord> nowPlayingFromJson(const Json& j, size_t queueMax) {
  if (!j.is_object()) return std::nullopt;
  auto hint = j.find("track");
  if (hint == j.end() || !hint->is_object()) return std::nullopt;
  NowPlayingRecord r;
  r.trackHint = *hint;
  r.trackRef = stringOr(j, "trackRef");
  r.positionMs = std::max<int64_t>(intOr(j, "positionMs", 0), 0);
  r.playing = boolOr(j, "playing", false);
  r.ratePermille =
      static_cast<int>(std::clamp<int64_t>(intOr(j, "ratePermille", 1000), 100, 10000));
  r.durationMs = std::max<int64_t>(intOr(j, "durationMs", 0), 0);
  r.capturedAt = std::max<int64_t>(intOr(j, "capturedAt", 0), 0);
  if (auto q = j.find("queue"); q != j.end() && q->is_array()) {
    for (const auto& v : *q) {
      if (v.is_object()) r.queue.push_back(v);
      if (r.queue.size() >= queueMax) break;
    }
  }
  return r;
}

std::optional<NowPlayingRecord> getNowPlaying(Database& db, std::string_view deviceId) {
  auto st = db.prepare(std::string("SELECT ") + kColumns + " FROM now_playing WHERE device_id = ?");
  st.bindText(1, deviceId);
  if (!st.step()) return std::nullopt;
  return rowToRecord(st);
}

std::vector<NowPlayingRecord> listNowPlaying(Database& db) {
  auto st = db.prepare(std::string("SELECT ") + kColumns + " FROM now_playing ORDER BY device_id ASC");
  std::vector<NowPlayingRecord> out;
  while (st.step()) out.push_back(rowToRecord(st));
  return out;
}

void upsertNowPlaying(Database& db, const NowPlayingRecord& rec) {
  auto st = db.prepare(
      "INSERT INTO now_playing (device_id, name, track_ref, track_hint, position_ms, playing, "
      "rate_permille, duration_ms, captured_at, queue) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?) "
      "ON CONFLICT(device_id) DO UPDATE SET name = excluded.name, track_ref = excluded.track_ref, "
      "track_hint = excluded.track_hint, position_ms = excluded.position_ms, "
      "playing = excluded.playing, rate_permille = excluded.rate_permille, "
      "duration_ms = excluded.duration_ms, captured_at = excluded.captured_at, "
      "queue = excluded.queue");
  st.bindText(1, rec.deviceId);
  st.bindText(2, rec.name);
  st.bindText(3, rec.trackRef);
  st.bindText(4, dumpJson(rec.trackHint));
  st.bindInt64(5, rec.positionMs);
  st.bindInt64(6, rec.playing ? 1 : 0);
  st.bindInt64(7, rec.ratePermille);
  st.bindInt64(8, rec.durationMs);
  st.bindInt64(9, rec.capturedAt);
  st.bindText(10, dumpHints(rec.queue));
  st.step();
}

int64_t deleteNowPlaying(Database& db, std::string_view deviceId) {
  auto st = db.prepare("DELETE FROM now_playing WHERE device_id = ?");
  st.bindText(1, deviceId);
  st.step();
  return db.changes();
}

int64_t clearNowPlaying(Database& db) {
  db.prepare("DELETE FROM now_playing").step();
  return db.changes();
}

} // namespace yinxia::db
