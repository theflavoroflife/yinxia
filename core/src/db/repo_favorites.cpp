#include "db/repo_favorites.h"

#include <stdexcept>

#include "db/repo_changelog.h"
#include "db/track_identity.h"

namespace yinxia::db {
namespace {

constexpr const char* kFavoriteColumns =
    "track_id, track_ref, added_at, rev, updated_at, device_id, deleted_at";

FavoriteRecord rowToFavorite(const Statement& stmt) {
  FavoriteRecord r;
  r.trackId = stmt.columnText(0);
  r.trackRef = stmt.columnIsNull(1) ? std::nullopt : std::optional<std::string>(stmt.columnText(1));
  r.addedAt = stmt.columnInt64(2);
  r.rev = stmt.columnInt64(3);
  r.updatedAt = stmt.columnInt64(4);
  r.deviceId = stmt.columnText(5);
  r.deletedAt = stmt.columnIsNull(6) ? std::nullopt : std::optional<int64_t>(stmt.columnInt64(6));
  return r;
}

// design.md §6.7：随 change_log 走的快照。收藏的跨设备身份不是 track_id（本机
// UUID），而是 track hint——所以 upsert 和 delete 都带上，接收方两种变更都要
// 靠它在本机库里找回自己的 track 行（sync/apply.h）。
Json snapshot(Database& db,
              std::string_view trackId,
              const std::optional<std::string_view>& trackRef,
              int64_t addedAt) {
  Json p{{"trackId", std::string(trackId)},
         {"trackRef", trackRef ? Json(std::string(*trackRef)) : Json(nullptr)},
         {"addedAt", addedAt}};
  if (auto hint = trackHintOf(db, trackId)) p["track"] = *hint;
  return p;
}

} // namespace

int64_t addFavorite(Database& db,
                     std::string_view trackId,
                     std::optional<std::string_view> trackRef,
                     int64_t now,
                     std::string_view deviceId) {
  bool exists = false;
  bool wasDeleted = false;
  int64_t newRev = 0;
  {
    auto find = db.prepare("SELECT rev, deleted_at FROM favorites WHERE track_id = ?");
    find.bindText(1, trackId);
    if (find.step()) {
      exists = true;
      newRev = find.columnInt64(0) + 1;
      wasDeleted = !find.columnIsNull(1);
    }
  }

  if (!exists) {
    auto ins = db.prepare(
        "INSERT INTO favorites (track_id, track_ref, added_at, rev, updated_at, device_id, deleted_at) "
        "VALUES (?, ?, ?, 0, ?, ?, NULL)");
    ins.bindText(1, trackId);
    if (trackRef) ins.bindText(2, *trackRef); else ins.bindNull(2);
    ins.bindInt64(3, now);
    ins.bindInt64(4, now);
    ins.bindText(5, deviceId);
    ins.step();
  } else if (wasDeleted) {
    // 重新收藏：清掉墓碑，并把 added_at 也推到现在（见头文件注释里的取舍说明）。
    auto upd = db.prepare(
        "UPDATE favorites SET track_ref = ?, added_at = ?, rev = ?, updated_at = ?, device_id = ?, "
        "deleted_at = NULL WHERE track_id = ?");
    if (trackRef) upd.bindText(1, *trackRef); else upd.bindNull(1);
    upd.bindInt64(2, now);
    upd.bindInt64(3, newRev);
    upd.bindInt64(4, now);
    upd.bindText(5, deviceId);
    upd.bindText(6, trackId);
    upd.step();
  } else {
    // 已经在收藏里：只刷新 track_ref/updated_at，不动 added_at，避免重复点击
    // 收藏把这一项在列表里顶到最前面。
    auto upd = db.prepare(
        "UPDATE favorites SET track_ref = ?, rev = ?, updated_at = ?, device_id = ? "
        "WHERE track_id = ?");
    if (trackRef) upd.bindText(1, *trackRef); else upd.bindNull(1);
    upd.bindInt64(2, newRev);
    upd.bindInt64(3, now);
    upd.bindText(4, deviceId);
    upd.bindText(5, trackId);
    upd.step();
  }

  append(db, "favorites", std::string(trackId), ChangeOp::kUpsert, newRev, now, deviceId,
         snapshot(db, trackId, trackRef, now));
  return newRev;
}

void removeFavorite(Database& db,
                     std::string_view trackId,
                     int64_t now,
                     std::string_view deviceId) {
  int64_t newRev = 0;
  int64_t addedAt = 0;
  std::optional<std::string> trackRef;
  {
    auto find = db.prepare("SELECT rev, added_at, track_ref FROM favorites WHERE track_id = ?");
    find.bindText(1, trackId);
    if (!find.step()) {
      throw std::runtime_error("repo_favorites: favorite not found: " + std::string(trackId));
    }
    newRev = find.columnInt64(0) + 1;
    addedAt = find.columnInt64(1);
    if (!find.columnIsNull(2)) trackRef = find.columnText(2);
  }

  auto upd = db.prepare(
      "UPDATE favorites SET deleted_at = ?, rev = ?, updated_at = ?, device_id = ? "
      "WHERE track_id = ?");
  upd.bindInt64(1, now);
  upd.bindInt64(2, newRev);
  upd.bindInt64(3, now);
  upd.bindText(4, deviceId);
  upd.bindText(5, trackId);
  upd.step();

  append(db, "favorites", std::string(trackId), ChangeOp::kDelete, newRev, now, deviceId,
         snapshot(db, trackId, trackRef, addedAt));
}

bool isFavorite(Database& db, std::string_view trackId) {
  auto stmt = db.prepare(
      "SELECT 1 FROM favorites WHERE track_id = ? AND deleted_at IS NULL");
  stmt.bindText(1, trackId);
  return stmt.step();
}

std::optional<FavoriteRecord> getFavorite(Database& db, std::string_view trackId) {
  auto stmt = db.prepare(std::string("SELECT ") + kFavoriteColumns +
                          " FROM favorites WHERE track_id = ?");
  stmt.bindText(1, trackId);
  if (!stmt.step()) return std::nullopt;
  return rowToFavorite(stmt);
}

std::vector<FavoriteRecord> listFavorites(Database& db) {
  auto stmt = db.prepare(std::string("SELECT ") + kFavoriteColumns +
                          " FROM favorites WHERE deleted_at IS NULL "
                          "ORDER BY added_at DESC, track_id ASC");
  std::vector<FavoriteRecord> out;
  while (stmt.step()) out.push_back(rowToFavorite(stmt));
  return out;
}

} // namespace yinxia::db
