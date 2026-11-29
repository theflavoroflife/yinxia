#include "db/repo_meta.h"

#include "util/uuidv7.h"

namespace yinxia::db {

std::optional<std::string> getMeta(Database& db, std::string_view key) {
  auto st = db.prepare("SELECT value FROM meta WHERE key = ?");
  st.bindText(1, key);
  if (!st.step()) return std::nullopt;
  return st.columnText(0);
}

void setMeta(Database& db, std::string_view key, std::string_view value) {
  auto st = db.prepare(
      "INSERT INTO meta (key, value) VALUES (?, ?) "
      "ON CONFLICT(key) DO UPDATE SET value = excluded.value");
  st.bindText(1, key);
  st.bindText(2, value);
  st.step();
}

std::string ensureDeviceId(Database& db) {
  if (auto existing = getMeta(db, kMetaDeviceId); existing && !existing->empty()) {
    return *existing;
  }
  std::string id = util::uuidv7();
  setMeta(db, kMetaDeviceId, id);
  return id;
}

} // namespace yinxia::db
