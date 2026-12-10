#include "db/migrations.h"

#include "generated/db/migrations_data.h"

#include <sqlite3.h>

#include <stdexcept>
#include <string>

namespace yinxia::db {
namespace {

struct Migration {
  int version;
  const char* sql;
};

// 顺序必须和 version 严格递增；migrate() 从 currentVersion+1 开始依次执行到
// targetVersion。新增迁移时在末尾追加一行，不要改动或重排已发布的旧条目——
// 这张表和落在用户机器上的 user_version 是强绑定的。
constexpr Migration kMigrations[] = {
    {1, embedded::kMigration001Init},
    {2, embedded::kMigration002SyncPending},
    {3, embedded::kMigration003BackfillChangelog},
    {4, embedded::kMigration004DownloadsKind},
    {5, embedded::kMigration005StorageSources},
    {6, embedded::kMigration006MailboxSync},
    {7, embedded::kMigration007RootsRev},
    {8, embedded::kMigration008PeerLocations},
    {9, embedded::kMigration009NowPlaying},
};

void execScript(sqlite3* raw, const char* sql) {
  char* errMsg = nullptr;
  if (sqlite3_exec(raw, sql, nullptr, nullptr, &errMsg) != SQLITE_OK) {
    std::string msg = errMsg ? errMsg : "unknown sqlite error";
    sqlite3_free(errMsg);
    throw std::runtime_error(std::string("migration failed: ") + msg);
  }
}

void setUserVersion(sqlite3* raw, int version) {
  // user_version 是整数 pragma，sqlite3 的 prepared statement 不支持给它
  // bind 参数，这里用字符串拼接——version 永远来自上面编译期常量表，
  // 不是外部输入，不存在注入风险。
  execScript(raw, ("PRAGMA user_version = " + std::to_string(version)).c_str());
}

} // namespace

int currentSchemaVersion(Database& db) {
  auto stmt = db.prepare("PRAGMA user_version");
  if (!stmt.step()) {
    throw std::runtime_error("PRAGMA user_version returned no row");
  }
  return static_cast<int>(stmt.columnInt64(0));
}

void migrate(Database& db, int targetVersion) {
  sqlite3* raw = db.handle();
  int current = currentSchemaVersion(db);
  if (current > embedded::kLatestVersion) {
    throw std::runtime_error(
        "database schema version " + std::to_string(current) +
        " is newer than this build supports (" + std::to_string(embedded::kLatestVersion) +
        "); refusing to start");
  }
  for (const auto& m : kMigrations) {
    if (m.version <= current) continue;
    if (m.version > targetVersion) break;
    auto txn = db.begin();
    execScript(raw, m.sql);
    setUserVersion(raw, m.version);
    txn.commit();
  }
}

void migrate(Database& db) {
  migrate(db, embedded::kLatestVersion);
}

} // namespace yinxia::db
