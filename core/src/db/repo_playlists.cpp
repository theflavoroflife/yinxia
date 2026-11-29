#include "db/repo_playlists.h"

#include <stdexcept>

#include "db/repo_changelog.h"
#include "util/uuidv7.h"

namespace yinxia::db {
namespace {

constexpr const char* kPlaylistColumns =
    "id, name, sort_key, created_at, rev, updated_at, device_id, deleted_at";

constexpr const char* kItemColumns =
    "id, playlist_id, track_id, track_ref, sort_key, added_at, rev, updated_at, device_id, deleted_at";

PlaylistRecord rowToPlaylist(const Statement& stmt) {
  PlaylistRecord r;
  r.id = stmt.columnText(0);
  r.name = stmt.columnText(1);
  r.sortKey = stmt.columnText(2);
  r.createdAt = stmt.columnInt64(3);
  r.rev = stmt.columnInt64(4);
  r.updatedAt = stmt.columnInt64(5);
  r.deviceId = stmt.columnText(6);
  r.deletedAt = stmt.columnIsNull(7) ? std::nullopt : std::optional<int64_t>(stmt.columnInt64(7));
  return r;
}

PlaylistItemRecord rowToItem(const Statement& stmt) {
  PlaylistItemRecord r;
  r.id = stmt.columnText(0);
  r.playlistId = stmt.columnText(1);
  r.trackId = stmt.columnIsNull(2) ? std::nullopt : std::optional<std::string>(stmt.columnText(2));
  r.trackRef = stmt.columnIsNull(3) ? std::nullopt : std::optional<std::string>(stmt.columnText(3));
  r.sortKey = stmt.columnText(4);
  r.addedAt = stmt.columnInt64(5);
  r.rev = stmt.columnInt64(6);
  r.updatedAt = stmt.columnInt64(7);
  r.deviceId = stmt.columnText(8);
  r.deletedAt = stmt.columnIsNull(9) ? std::nullopt : std::optional<int64_t>(stmt.columnInt64(9));
  return r;
}

// renamePlaylist/movePlaylist/deletePlaylist/removeItem/moveItem 都要先拿到
// 当前 rev 才能 +1；查不到就说明调用方传了个不存在的 id，这是逻辑错误而不是
// 正常的"空结果"，所以直接抛异常，而不是让调用方再额外判断一次返回值。
int64_t currentPlaylistRev(Database& db, std::string_view id) {
  auto stmt = db.prepare("SELECT rev FROM playlists WHERE id = ?");
  stmt.bindText(1, id);
  if (!stmt.step()) {
    throw std::runtime_error("repo_playlists: playlist not found: " + std::string(id));
  }
  return stmt.columnInt64(0);
}

int64_t currentItemRev(Database& db, std::string_view id) {
  auto stmt = db.prepare("SELECT rev FROM playlist_items WHERE id = ?");
  stmt.bindText(1, id);
  if (!stmt.step()) {
    throw std::runtime_error("repo_playlists: playlist item not found: " + std::string(id));
  }
  return stmt.columnInt64(0);
}

} // namespace

std::string createPlaylist(Database& db,
                            std::string_view name,
                            std::string_view sortKey,
                            int64_t now,
                            std::string_view deviceId) {
  std::string id = util::uuidv7();
  auto ins = db.prepare(
      "INSERT INTO playlists (id, name, sort_key, created_at, rev, updated_at, device_id, deleted_at) "
      "VALUES (?, ?, ?, ?, 0, ?, ?, NULL)");
  ins.bindText(1, id);
  ins.bindText(2, name);
  ins.bindText(3, sortKey);
  ins.bindInt64(4, now);
  ins.bindInt64(5, now);
  ins.bindText(6, deviceId);
  ins.step();

  append(db, "playlists", id, ChangeOp::kUpsert, 0, now, deviceId);
  return id;
}

void renamePlaylist(Database& db,
                     std::string_view playlistId,
                     std::string_view newName,
                     int64_t now,
                     std::string_view deviceId) {
  int64_t newRev = currentPlaylistRev(db, playlistId) + 1;
  auto upd = db.prepare(
      "UPDATE playlists SET name = ?, rev = ?, updated_at = ?, device_id = ? WHERE id = ?");
  upd.bindText(1, newName);
  upd.bindInt64(2, newRev);
  upd.bindInt64(3, now);
  upd.bindText(4, deviceId);
  upd.bindText(5, playlistId);
  upd.step();

  append(db, "playlists", std::string(playlistId), ChangeOp::kUpsert, newRev, now, deviceId);
}

void movePlaylist(Database& db,
                   std::string_view playlistId,
                   std::string_view newSortKey,
                   int64_t now,
                   std::string_view deviceId) {
  int64_t newRev = currentPlaylistRev(db, playlistId) + 1;
  auto upd = db.prepare(
      "UPDATE playlists SET sort_key = ?, rev = ?, updated_at = ?, device_id = ? WHERE id = ?");
  upd.bindText(1, newSortKey);
  upd.bindInt64(2, newRev);
  upd.bindInt64(3, now);
  upd.bindText(4, deviceId);
  upd.bindText(5, playlistId);
  upd.step();

  append(db, "playlists", std::string(playlistId), ChangeOp::kUpsert, newRev, now, deviceId);
}

void deletePlaylist(Database& db,
                     std::string_view playlistId,
                     int64_t now,
                     std::string_view deviceId) {
  int64_t newRev = currentPlaylistRev(db, playlistId) + 1;
  auto upd = db.prepare(
      "UPDATE playlists SET deleted_at = ?, rev = ?, updated_at = ?, device_id = ? WHERE id = ?");
  upd.bindInt64(1, now);
  upd.bindInt64(2, newRev);
  upd.bindInt64(3, now);
  upd.bindText(4, deviceId);
  upd.bindText(5, playlistId);
  upd.step();

  append(db, "playlists", std::string(playlistId), ChangeOp::kDelete, newRev, now, deviceId);
}

std::optional<PlaylistRecord> getPlaylistById(Database& db, std::string_view id) {
  auto stmt = db.prepare(std::string("SELECT ") + kPlaylistColumns + " FROM playlists WHERE id = ?");
  stmt.bindText(1, id);
  if (!stmt.step()) return std::nullopt;
  return rowToPlaylist(stmt);
}

std::vector<PlaylistRecord> listPlaylists(Database& db) {
  auto stmt = db.prepare(std::string("SELECT ") + kPlaylistColumns +
                          " FROM playlists WHERE deleted_at IS NULL ORDER BY sort_key ASC");
  std::vector<PlaylistRecord> out;
  while (stmt.step()) out.push_back(rowToPlaylist(stmt));
  return out;
}

std::string addItem(Database& db,
                     std::string_view playlistId,
                     std::optional<std::string_view> trackId,
                     std::optional<std::string_view> trackRef,
                     std::string_view sortKey,
                     int64_t now,
                     std::string_view deviceId) {
  if (!trackId && !trackRef) {
    throw std::invalid_argument("repo_playlists: addItem requires trackId or trackRef");
  }
  std::string id = util::uuidv7();
  auto ins = db.prepare(
      "INSERT INTO playlist_items (id, playlist_id, track_id, track_ref, sort_key, added_at, rev, "
      "updated_at, device_id, deleted_at) VALUES (?, ?, ?, ?, ?, ?, 0, ?, ?, NULL)");
  ins.bindText(1, id);
  ins.bindText(2, playlistId);
  if (trackId) ins.bindText(3, *trackId); else ins.bindNull(3);
  if (trackRef) ins.bindText(4, *trackRef); else ins.bindNull(4);
  ins.bindText(5, sortKey);
  ins.bindInt64(6, now);
  ins.bindInt64(7, now);
  ins.bindText(8, deviceId);
  ins.step();

  append(db, "playlist_items", id, ChangeOp::kUpsert, 0, now, deviceId);
  return id;
}

void removeItem(Database& db,
                std::string_view itemId,
                int64_t now,
                std::string_view deviceId) {
  int64_t newRev = currentItemRev(db, itemId) + 1;
  auto upd = db.prepare(
      "UPDATE playlist_items SET deleted_at = ?, rev = ?, updated_at = ?, device_id = ? WHERE id = ?");
  upd.bindInt64(1, now);
  upd.bindInt64(2, newRev);
  upd.bindInt64(3, now);
  upd.bindText(4, deviceId);
  upd.bindText(5, itemId);
  upd.step();

  append(db, "playlist_items", std::string(itemId), ChangeOp::kDelete, newRev, now, deviceId);
}

void moveItem(Database& db,
              std::string_view itemId,
              std::string_view newSortKey,
              int64_t now,
              std::string_view deviceId) {
  int64_t newRev = currentItemRev(db, itemId) + 1;
  auto upd = db.prepare(
      "UPDATE playlist_items SET sort_key = ?, rev = ?, updated_at = ?, device_id = ? WHERE id = ?");
  upd.bindText(1, newSortKey);
  upd.bindInt64(2, newRev);
  upd.bindInt64(3, now);
  upd.bindText(4, deviceId);
  upd.bindText(5, itemId);
  upd.step();

  append(db, "playlist_items", std::string(itemId), ChangeOp::kUpsert, newRev, now, deviceId);
}

std::vector<PlaylistItemRecord> listItems(Database& db, std::string_view playlistId) {
  auto stmt = db.prepare(std::string("SELECT ") + kItemColumns +
                          " FROM playlist_items WHERE playlist_id = ? AND deleted_at IS NULL "
                          "ORDER BY sort_key ASC");
  stmt.bindText(1, playlistId);
  std::vector<PlaylistItemRecord> out;
  while (stmt.step()) out.push_back(rowToItem(stmt));
  return out;
}

} // namespace yinxia::db
