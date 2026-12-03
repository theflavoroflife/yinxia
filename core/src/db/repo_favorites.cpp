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
  std::vector<std::string> ids;
  {
    auto group = db.prepare("SELECT COALESCE(group_key,'id:' || id) FROM tracks WHERE id=?");
    group.bindText(1, trackId);
    if (!group.step()) {
      throw std::runtime_error("repo_favorites: favorite not found: " + std::string(trackId));
    }
    const auto key = group.columnText(0);
    auto find = db.prepare(
        "SELECT f.track_id FROM favorites f JOIN tracks t ON t.id=f.track_id "
        "WHERE f.deleted_at IS NULL AND COALESCE(t.group_key,'id:' || t.id)=?");
    find.bindText(1, key);
    while (find.step()) ids.push_back(find.columnText(0));
  }
  if (ids.empty()) {
    throw std::runtime_error("repo_favorites: favorite not found: " + std::string(trackId));
  }
  for (const auto& id : ids) {
    int64_t newRev = 0;
    int64_t addedAt = 0;
    std::optional<std::string> trackRef;
    {
      auto find = db.prepare("SELECT rev, added_at, track_ref FROM favorites WHERE track_id = ?");
      find.bindText(1, id);
      if (!find.step()) throw std::runtime_error("repo_favorites: favorite disappeared");
      newRev = find.columnInt64(0) + 1;
      addedAt = find.columnInt64(1);
      if (!find.columnIsNull(2)) trackRef = find.columnText(2);
    }
    auto upd = db.prepare(
        "UPDATE favorites SET deleted_at = ?, rev = ?, updated_at = ?, device_id = ? "
        "WHERE track_id = ? AND deleted_at IS NULL");
    upd.bindInt64(1, now);
    upd.bindInt64(2, newRev);
    upd.bindInt64(3, now);
    upd.bindText(4, deviceId);
    upd.bindText(5, id);
    upd.step();
    append(db, "favorites", id, ChangeOp::kDelete, newRev, now, deviceId,
           snapshot(db, id, trackRef, addedAt));
  }
}

bool isFavorite(Database& db, std::string_view trackId) {
  std::string groupKey;
  {
    auto group = db.prepare("SELECT COALESCE(group_key,'id:' || id) FROM tracks WHERE id=?");
    group.bindText(1, trackId);
    if (!group.step()) return false;
    groupKey = group.columnText(0);
  }
  auto stmt = db.prepare(
      "SELECT 1 FROM favorites f JOIN tracks t ON t.id=f.track_id "
      "WHERE f.deleted_at IS NULL AND COALESCE(t.group_key,'id:' || t.id)=? LIMIT 1");
  stmt.bindText(1, groupKey);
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
  auto stmt = db.prepare(
      "SELECT f.track_id,f.track_ref,f.added_at,f.rev,f.updated_at,f.device_id,f.deleted_at "
      "FROM favorites f JOIN tracks t ON t.id=f.track_id "
      "WHERE f.deleted_at IS NULL AND t.deleted_at IS NULL AND f.track_id=("
      "SELECT f2.track_id FROM favorites f2 JOIN tracks t2 ON t2.id=f2.track_id "
      "LEFT JOIN roots r2 ON r2.id=t2.root_id WHERE f2.deleted_at IS NULL "
      "AND COALESCE(t2.group_key,'id:' || t2.id)=COALESCE(t.group_key,'id:' || t.id) "
      "ORDER BY EXISTS(SELECT 1 FROM track_cache c WHERE c.track_id=t2.id "
      "AND c.src_mtime=t2.mtime) DESC,COALESCE(r2.priority,100) ASC,t2.bitrate DESC,t2.id ASC "
      "LIMIT 1) ORDER BY f.added_at DESC, f.track_id ASC");
  std::vector<FavoriteRecord> out;
  while (stmt.step()) out.push_back(rowToFavorite(stmt));
  return out;
}

} // namespace yinxia::db
