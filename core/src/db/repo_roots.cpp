#include "db/repo_roots.h"

#include <stdexcept>
#include <unordered_set>
#include <utility>

#include "db/repo_favorites.h"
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
  r.kind = stmt.columnText(4);
  if (!stmt.columnIsNull(5)) r.accountId = stmt.columnText(5);
  if (!stmt.columnIsNull(6)) r.displayName = stmt.columnText(6);
  if (!stmt.columnIsNull(7)) r.locator = stmt.columnText(7);
  r.priority = stmt.columnInt64(8);
  r.syncEnabled = stmt.columnInt64(9) != 0;
  r.state = stmt.columnText(10);
  r.updatedAt = stmt.columnInt64(11);
  r.lastScanAt = stmt.columnInt64(12);
  r.rev = stmt.columnInt64(13);
  r.deviceId = stmt.columnText(14);
  return r;
}

constexpr const char* kRootColumns =
    "id, path, enabled, added_at, kind, account_id, display_name, locator, "
    "priority, sync_enabled, state, updated_at, last_scan_at, rev, device_id";

// `path` 是不是落在 `base` 这一层或更深处。只认整个路径段：/a/bc 不算在 /a/b 之下。
// iOS 上分隔符是 '/'，用例在 Windows 上跑会写 '\\'，两种都认。
bool isUnder(std::string_view path, std::string_view base) {
  if (path == base) return true;
  if (path.size() <= base.size() || path.compare(0, base.size(), base) != 0) {
    return false;
  }
  const char separator = path[base.size()];
  return separator == '/' || separator == '\\';
}

} // namespace

std::string addRoot(Database& db, std::string_view path, int64_t now) {
  if (path.empty()) {
    throw std::invalid_argument("repo_roots: path must not be empty");
  }
  if (auto existing = getRootByPath(db, path)) {
    return existing->id;
  }

  std::string id = util::uuidv7();
  auto st = db.prepare("INSERT INTO roots (id, path, enabled, added_at, priority) VALUES (?, ?, 1, ?, 10)");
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
    // 先给该根下曲目的收藏打墓碑（design.md §12.1「刻意没改」的第一条，随 L1
    // 同步一起补上）：favorites.track_id 是 ON DELETE CASCADE，roots 行一删它们
    // 就被物理带走，不先记一笔别的设备上的收藏永远留着。必须排在
    // softDeleteMissing 之前——快照里的 track hint 只对存活曲目生成。
    // 歌单项不记：playlist_items.track_id 是 SET NULL，条目还在（变成「不可用
    // 条目」），那是用户资料，不该因为这台机器移除了目录就在别的设备上消失。
    std::vector<std::string> favoriteIds;
    {
      auto st = db.prepare(
          "SELECT f.track_id FROM favorites f JOIN tracks t ON t.id = f.track_id "
          "WHERE t.root_id = ? AND f.deleted_at IS NULL");
      st.bindText(1, rootId);
      while (st.step()) favoriteIds.push_back(st.columnText(0));
    }
    for (const auto& trackId : favoriteIds) removeFavorite(db, trackId, now, deviceId);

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
      "SELECT r.id, r.path, r.enabled, r.added_at, r.kind, r.account_id, r.display_name, "
      "       r.locator, r.priority, r.sync_enabled, r.state, r.updated_at, r.last_scan_at, r.rev, r.device_id, "
      "       COUNT(t.id) AS track_count "
      "FROM roots r "
      "LEFT JOIN tracks t ON t.root_id = r.id AND t.deleted_at IS NULL "
      "GROUP BY r.id "
      "ORDER BY r.added_at ASC, r.id ASC");
  std::vector<RootRecord> out;
  while (st.step()) {
    auto r = rowToRecord(st);
    r.trackCount = st.columnInt64(15);
    out.push_back(std::move(r));
  }
  return out;
}

RebaseCounts rebasePaths(Database& db, std::string_view from, std::string_view to, int64_t now) {
  RebaseCounts counts;
  if (from.empty() || to.empty() || from == to) return counts;

  // 先收齐再改：一边遍历 SELECT 一边改同一张表，没走到的那几行会不会被跳过没有保证。
  // (id, 新路径)
  std::vector<std::pair<std::string, std::string>> moves;
  {
    auto st = db.prepare("SELECT id, path FROM roots WHERE kind = 'local'");
    while (st.step()) {
      const auto path = st.columnText(1);
      if (isUnder(path, from)) {
        moves.emplace_back(st.columnText(0), std::string(to) + path.substr(from.size()));
      }
    }
  }
  for (const auto& [id, newPath] : moves) {
    auto existing = db.prepare("SELECT id FROM roots WHERE path = ?");
    existing.bindText(1, newPath);
    if (existing.step() && existing.columnText(0) != id) {
      // 撞上了，见头文件。曲目随外键 cascade 一起走，和 removeRoot(deleteTracks=false) 一样。
      auto drop = db.prepare("DELETE FROM roots WHERE id = ?");
      drop.bindText(1, id);
      drop.step();
    } else {
      auto upd = db.prepare("UPDATE roots SET path = ? WHERE id = ?");
      upd.bindText(1, newPath);
      upd.bindText(2, id);
      upd.step();
    }
    ++counts.roots;
  }

  moves.clear();
  {
    auto st = db.prepare("SELECT id, file_path FROM downloads WHERE file_path IS NOT NULL");
    while (st.step()) {
      const auto file = st.columnText(1);
      if (isUnder(file, from)) {
        moves.emplace_back(st.columnText(0), std::string(to) + file.substr(from.size()));
      }
    }
  }
  for (const auto& [id, newPath] : moves) {
    auto upd = db.prepare("UPDATE downloads SET file_path = ?, updated_at = ? WHERE id = ?");
    upd.bindText(1, newPath);
    upd.bindInt64(2, now);
    upd.bindText(3, id);
    upd.step();
    ++counts.downloads;
  }
  return counts;
}

Json rootSyncPayload(Database& db, const RootRecord& root) {
  Json hint = nullptr;
  if (root.accountId) {
    auto st = db.prepare("SELECT kind, identity FROM accounts WHERE id = ?");
    st.bindText(1, *root.accountId);
    if (st.step()) hint = Json{{"kind", st.columnText(0)}, {"identity", st.columnText(1)}};
  }
  Json p{{"kind", root.kind},
         {"path", root.path},
         {"locator", root.locator ? Json(*root.locator) : Json(nullptr)},
         {"displayName", root.displayName ? Json(*root.displayName) : Json(nullptr)},
         {"priority", root.priority},
         {"accountHint", std::move(hint)}};
  return p;
}

} // namespace yinxia::db
