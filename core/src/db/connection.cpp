#include "db/connection.h"
#include "util/pinyin.h"

#include <sqlite3.h>

#include <stdexcept>
#include <utility>
#include <vector>

namespace yinxia::db {
namespace {

// 消息带上 §4.1 的错误码前缀：yx_call 按冒号前那一段归类，不带的话所有
// 数据库错误都成了 internal——"磁盘满了"和"库被占用"本该给 UI 不同的提示。
const char* errorCodePrefix(sqlite3* db) {
  if (!db) return "db_error";
  switch (sqlite3_errcode(db) & 0xFF) {
    case SQLITE_FULL: return "no_space";
    case SQLITE_BUSY:
    case SQLITE_LOCKED: return "busy";
    default: return "db_error";
  }
}

[[noreturn]] void throwSqliteError(sqlite3* db, const std::string& what) {
  std::string msg = std::string(errorCodePrefix(db)) + ": " + what + ": " +
                    (db ? sqlite3_errmsg(db) : "unknown sqlite error");
  throw std::runtime_error(msg);
}

void exec(sqlite3* db, const char* sql) {
  char* errMsg = nullptr;
  if (sqlite3_exec(db, sql, nullptr, nullptr, &errMsg) != SQLITE_OK) {
    std::string msg = errMsg ? errMsg : "unknown sqlite error";
    sqlite3_free(errMsg);
    throw std::runtime_error(std::string(errorCodePrefix(db)) + ": sqlite exec failed: " + msg);
  }
}

// 自定义 SQLite 确定性函数：yx_match(query, field1, [field2, ...]) -> 0 | 1。
// 支持中文原文、大小写不敏感子串、全拼、首字母简拼、多音字以及多词跨字段匹配。
void sqliteYxMatch(sqlite3_context* ctx, int argc, sqlite3_value** argv) {
  if (argc < 2) {
    sqlite3_result_int(ctx, 0);
    return;
  }
  const unsigned char* qPtr = sqlite3_value_text(argv[0]);
  const int qBytes = sqlite3_value_bytes(argv[0]);
  const std::string_view query(
      qPtr ? reinterpret_cast<const char*>(qPtr) : "",
      qPtr && qBytes > 0 ? static_cast<size_t>(qBytes) : 0);

  std::vector<std::string_view> fields;
  fields.reserve(static_cast<size_t>(argc - 1));
  for (int i = 1; i < argc; ++i) {
    const unsigned char* fPtr = sqlite3_value_text(argv[i]);
    const int fBytes = sqlite3_value_bytes(argv[i]);
    if (fPtr && fBytes > 0) {
      fields.emplace_back(reinterpret_cast<const char*>(fPtr), static_cast<size_t>(fBytes));
    }
  }
  sqlite3_result_int(ctx, yinxia::util::matchesSearchFields(fields, query) ? 1 : 0);
}

} // namespace

// ---- Statement ----

Statement::Statement(Statement&& other) noexcept : stmt_(other.stmt_) {
  other.stmt_ = nullptr;
}

Statement& Statement::operator=(Statement&& other) noexcept {
  if (this != &other) {
    if (stmt_) sqlite3_finalize(stmt_);
    stmt_ = other.stmt_;
    other.stmt_ = nullptr;
  }
  return *this;
}

Statement::~Statement() {
  if (stmt_) sqlite3_finalize(stmt_);
}

void Statement::bindText(int index, std::string_view value) {
  // SQLITE_TRANSIENT：让 sqlite3 自己拷贝一份，调用方的 string_view 不需要
  // 存活到 step() 之后。
  if (sqlite3_bind_text(stmt_, index, value.data(), static_cast<int>(value.size()),
                         SQLITE_TRANSIENT) != SQLITE_OK) {
    throwSqliteError(sqlite3_db_handle(stmt_), "bindText");
  }
}

void Statement::bindInt64(int index, int64_t value) {
  if (sqlite3_bind_int64(stmt_, index, value) != SQLITE_OK) {
    throwSqliteError(sqlite3_db_handle(stmt_), "bindInt64");
  }
}

void Statement::bindNull(int index) {
  if (sqlite3_bind_null(stmt_, index) != SQLITE_OK) {
    throwSqliteError(sqlite3_db_handle(stmt_), "bindNull");
  }
}

bool Statement::step() {
  int rc = sqlite3_step(stmt_);
  if (rc == SQLITE_ROW) return true;
  if (rc == SQLITE_DONE) return false;
  throwSqliteError(sqlite3_db_handle(stmt_), "step");
}

std::string Statement::columnText(int index) const {
  const unsigned char* text = sqlite3_column_text(stmt_, index);
  int bytes = sqlite3_column_bytes(stmt_, index);
  if (!text) return std::string();
  return std::string(reinterpret_cast<const char*>(text), static_cast<size_t>(bytes));
}

int64_t Statement::columnInt64(int index) const {
  return sqlite3_column_int64(stmt_, index);
}

bool Statement::columnIsNull(int index) const {
  return sqlite3_column_type(stmt_, index) == SQLITE_NULL;
}

void Statement::reset() {
  sqlite3_reset(stmt_);
  sqlite3_clear_bindings(stmt_);
}

// ---- Transaction ----

Transaction::Transaction(sqlite3* db) : db_(db) {
  // BEGIN IMMEDIATE 而不是裸 BEGIN：避免"读锁升级成写锁"失败的经典 SQLite
  // 坑——一旦事务里真的要写，提前在 BEGIN 时就拿写锁，配合 busy_timeout
  // 等待，比执行到一半才发现拿不到写锁更可预期。
  exec(db_, "BEGIN IMMEDIATE");
  active_ = true;
}

Transaction::Transaction(Transaction&& other) noexcept
    : db_(other.db_), active_(other.active_) {
  other.db_ = nullptr;
  other.active_ = false;
}

Transaction& Transaction::operator=(Transaction&& other) noexcept {
  if (this != &other) {
    if (active_) sqlite3_exec(db_, "ROLLBACK", nullptr, nullptr, nullptr);
    db_ = other.db_;
    active_ = other.active_;
    other.db_ = nullptr;
    other.active_ = false;
  }
  return *this;
}

Transaction::~Transaction() {
  if (active_) {
    // 析构时仍 active 说明调用方没有显式 commit()——默认回滚，保证
    // "要么整笔写完整生效，要么完全不生效"：repo_* 的写操作必须同时落
    // 业务表 + change_log，这里是兜底，防止异常路径下只写了一半。
    sqlite3_exec(db_, "ROLLBACK", nullptr, nullptr, nullptr);
  }
}

void Transaction::commit() {
  exec(db_, "COMMIT");
  active_ = false;
}

// ---- Database ----

Database Database::open(const std::string& path) {
  sqlite3* db = nullptr;
  int rc = sqlite3_open_v2(path.c_str(), &db,
                            SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nullptr);
  if (rc != SQLITE_OK) {
    std::string msg = db ? sqlite3_errmsg(db) : "sqlite3_open_v2 failed";
    if (db) sqlite3_close(db);
    throw std::runtime_error("open database failed: " + msg);
  }

  // WAL：允许多个读者与一个写者并发，适合"扫描线程写、UI 线程读"的场景。
  exec(db, "PRAGMA journal_mode=WAL");
  // busy_timeout：WAL 下写者之间仍可能短暂互斥，宁可等待 5s 也不要让调用方
  // 立刻拿到 SQLITE_BUSY 自己写重试逻辑。
  exec(db, "PRAGMA busy_timeout=5000");
  // foreign_keys：SQLite 默认关闭外键约束检查，§5.2 的 schema 依赖它们生效
  // （比如 playlist_items.track_id 引用 tracks.id）。
  exec(db, "PRAGMA foreign_keys=ON");

  // 注册拼音/多词搜索函数 yx_match(query, field1, ...)，供歌曲/专辑/艺术家检索使用。
  if (sqlite3_create_function_v2(
          db, "yx_match", -1, SQLITE_UTF8 | SQLITE_DETERMINISTIC, nullptr,
          &sqliteYxMatch, nullptr, nullptr, nullptr) != SQLITE_OK) {
    std::string msg = sqlite3_errmsg(db);
    sqlite3_close(db);
    throw std::runtime_error("register yx_match failed: " + msg);
  }

  return Database(db);
}

Database::Database(Database&& other) noexcept : db_(other.db_) {
  other.db_ = nullptr;
}

Database& Database::operator=(Database&& other) noexcept {
  if (this != &other) {
    if (db_) sqlite3_close(db_);
    db_ = other.db_;
    other.db_ = nullptr;
  }
  return *this;
}

Database::~Database() {
  if (db_) sqlite3_close(db_);
}

Statement Database::prepare(std::string_view sql) {
  sqlite3_stmt* stmt = nullptr;
  int rc = sqlite3_prepare_v2(db_, sql.data(), static_cast<int>(sql.size()), &stmt, nullptr);
  if (rc != SQLITE_OK) {
    throwSqliteError(db_, "prepare(" + std::string(sql) + ")");
  }
  return Statement(stmt);
}

Transaction Database::begin() {
  return Transaction(db_);
}

int64_t Database::lastInsertRowId() const {
  return sqlite3_last_insert_rowid(db_);
}

int64_t Database::changes() const {
  return sqlite3_changes64(db_);
}

} // namespace yinxia::db
