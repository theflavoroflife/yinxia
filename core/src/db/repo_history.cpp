#include "db/repo_history.h"

#include <stdexcept>

namespace yinxia::db {
namespace {

constexpr const char* kHistoryColumns =
    "id, track_id, track_ref, played_at, position_ms, device_id";

HistoryRecord rowToHistory(const Statement& stmt) {
  HistoryRecord r;
  r.id = stmt.columnInt64(0);
  r.trackId = stmt.columnIsNull(1) ? std::nullopt : std::optional<std::string>(stmt.columnText(1));
  r.trackRef = stmt.columnIsNull(2) ? std::nullopt : std::optional<std::string>(stmt.columnText(2));
  r.playedAt = stmt.columnInt64(3);
  r.positionMs = stmt.columnInt64(4);
  r.deviceId = stmt.columnText(5);
  return r;
}

} // namespace

int64_t appendHistory(Database& db,
                       std::optional<std::string_view> trackId,
                       std::optional<std::string_view> trackRef,
                       int64_t playedAt,
                       int64_t positionMs,
                       std::string_view deviceId) {
  if (!trackId && !trackRef) {
    throw std::invalid_argument("repo_history: appendHistory requires trackId or trackRef");
  }
  auto ins = db.prepare(
      "INSERT INTO play_history (track_id, track_ref, played_at, position_ms, device_id) "
      "VALUES (?, ?, ?, ?, ?)");
  if (trackId) ins.bindText(1, *trackId); else ins.bindNull(1);
  if (trackRef) ins.bindText(2, *trackRef); else ins.bindNull(2);
  ins.bindInt64(3, playedAt);
  ins.bindInt64(4, positionMs);
  ins.bindText(5, deviceId);
  ins.step();
  return db.lastInsertRowId();
}

std::vector<HistoryRecord> listHistory(Database& db, int64_t offset, int64_t limit) {
  auto stmt = db.prepare(std::string("SELECT ") + kHistoryColumns +
                          " FROM play_history ORDER BY played_at DESC, id DESC LIMIT ? OFFSET ?");
  stmt.bindInt64(1, limit);
  stmt.bindInt64(2, offset);
  std::vector<HistoryRecord> out;
  while (stmt.step()) out.push_back(rowToHistory(stmt));
  return out;
}

int64_t clearHistory(Database& db, std::optional<int64_t> before) {
  if (before) {
    auto stmt = db.prepare("DELETE FROM play_history WHERE played_at < ?");
    stmt.bindInt64(1, *before);
    stmt.step();
  } else {
    db.prepare("DELETE FROM play_history").step();
  }
  return db.changes();
}

void savePlayState(Database& db,
                    std::string_view trackId,
                    int64_t positionMs,
                    int64_t now,
                    std::string_view deviceId) {
  auto stmt = db.prepare(
      "INSERT INTO play_state (track_id, position_ms, updated_at, device_id) VALUES (?, ?, ?, ?) "
      "ON CONFLICT(track_id) DO UPDATE SET position_ms = excluded.position_ms, "
      "updated_at = excluded.updated_at, device_id = excluded.device_id");
  stmt.bindText(1, trackId);
  stmt.bindInt64(2, positionMs);
  stmt.bindInt64(3, now);
  stmt.bindText(4, deviceId);
  stmt.step();
}

std::optional<PlayStateRecord> getPlayState(Database& db, std::string_view trackId) {
  auto stmt = db.prepare(
      "SELECT track_id, position_ms, updated_at, device_id FROM play_state WHERE track_id = ?");
  stmt.bindText(1, trackId);
  if (!stmt.step()) return std::nullopt;
  PlayStateRecord r;
  r.trackId = stmt.columnText(0);
  r.positionMs = stmt.columnInt64(1);
  r.updatedAt = stmt.columnInt64(2);
  r.deviceId = stmt.columnText(3);
  return r;
}

void clearPlayState(Database& db, std::string_view trackId) {
  auto stmt = db.prepare("DELETE FROM play_state WHERE track_id = ?");
  stmt.bindText(1, trackId);
  stmt.step();
}

} // namespace yinxia::db
