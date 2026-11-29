#include "db/repo_roots.h"

#include <stdexcept>
#include <unordered_set>

#include "db/repo_tracks.h"
#include "util/uuidv7.h"

namespace yinxia::db {
namespace {

RootRecord rowToRecord(const Statement& stmt) {
  RootRecord r;
  r.id = stmt.columnText(0);
  r.path = stmt.columnText(1);
  r.enabled = stmt.columnInt64(2) != 0;
  r.addedAt = stmt.columnInt64(3);
  return r;
}

constexpr const char* kRootColumns = "id, path, enabled, added_at";

} // namespace

std::string addRoot(Database& db, std::string_view path, int64_t now) {
  if (path.empty()) {
    throw std::invalid_argument("repo_roots: path must not be empty");
  }
  if (auto existing = getRootByPath(db, path)) {
    return existing->id;
  }

  std::string id = util::uuidv7();
  auto st = db.prepare("INSERT INTO roots (id, path, enabled, added_at) VALUES (?, ?, 1, ?)");
  st.bindText(1, id);
  st.bindText(2, path);
  st.bindInt64(3, now);
  st.step();
  return id;
}

void removeRoot(Database& db,
                std::string_view rootId,
                bool deleteTracks,
                int64_t now,
                std::string_view deviceId) {
  if (!getRootById(db, rootId)) {
    throw std::runtime_error("repo_roots: root not found: " + std::string(rootId));
  }

  if (deleteTracks) {
    // 空的 seenPaths = "这次扫描一个文件都没见到"，正好等价于"把这个根下的
    // 曲目全部打墓碑"。墓碑本身随后会被外键 cascade 带走，但 change_log 里的
    // 删除记录留下来了——这正是 deleteTracks=true 要的效果（见头文件）。
    softDeleteMissing(db, rootId, std::unordered_set<std::string>{}, now, deviceId);
  }

  auto st = db.prepare("DELETE FROM roots WHERE id = ?");
  st.bindText(1, rootId);
  st.step();
}

void setRootEnabled(Database& db, std::string_view rootId, bool enabled) {
  if (!getRootById(db, rootId)) {
    throw std::runtime_error("repo_roots: root not found: " + std::string(rootId));
  }
  auto st = db.prepare("UPDATE roots SET enabled = ? WHERE id = ?");
  st.bindInt64(1, enabled ? 1 : 0);
  st.bindText(2, rootId);
  st.step();
}

std::optional<RootRecord> getRootById(Database& db, std::string_view id) {
  auto st = db.prepare(std::string("SELECT ") + kRootColumns + " FROM roots WHERE id = ?");
  st.bindText(1, id);
  if (!st.step()) return std::nullopt;
  return rowToRecord(st);
}

std::optional<RootRecord> getRootByPath(Database& db, std::string_view path) {
  auto st = db.prepare(std::string("SELECT ") + kRootColumns + " FROM roots WHERE path = ?");
  st.bindText(1, path);
  if (!st.step()) return std::nullopt;
  return rowToRecord(st);
}

std::vector<RootRecord> listRoots(Database& db) {
  // 曲目数用 LEFT JOIN 一次查出来，而不是每个根再查一次——根的数量虽然少，
  // 但"列表里每行再发一条查询"是很容易扩散到别处的坏示范。
  auto st = db.prepare(
      "SELECT r.id, r.path, r.enabled, r.added_at, "
      "       COUNT(t.id) AS track_count "
      "FROM roots r "
      "LEFT JOIN tracks t ON t.root_id = r.id AND t.deleted_at IS NULL "
      "GROUP BY r.id, r.path, r.enabled, r.added_at "
      "ORDER BY r.added_at ASC, r.id ASC");
  std::vector<RootRecord> out;
  while (st.step()) {
    auto r = rowToRecord(st);
    r.trackCount = st.columnInt64(4);
    out.push_back(std::move(r));
  }
  return out;
}

} // namespace yinxia::db
