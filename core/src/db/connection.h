#pragma once
#include <cstdint>
#include <string>
#include <string_view>

struct sqlite3;
struct sqlite3_stmt;

namespace yinxia::db {

// design.md §14.2：围绕 sqlite3_stmt 的最小 RAII 封装。repo_* 类在它之上
// 实现具体查询，不直接碰 sqlite3 C API。
class Statement {
 public:
  Statement() = default;
  explicit Statement(sqlite3_stmt* stmt) : stmt_(stmt) {}
  Statement(Statement&& other) noexcept;
  Statement& operator=(Statement&& other) noexcept;
  Statement(const Statement&) = delete;
  Statement& operator=(const Statement&) = delete;
  ~Statement();

  void bindText(int index, std::string_view value);
  void bindInt64(int index, int64_t value);
  void bindNull(int index);

  // 执行一步。true 表示取到一行（SQLITE_ROW），false 表示结束（SQLITE_DONE）。
  // 出错时抛 std::runtime_error——仅在 db/ 模块内部使用异常，repo_* 对外
  // 的公开接口负责捕获并转成 Result<T>（design.md §14.8 的模块边界约定）。
  bool step();

  std::string columnText(int index) const;
  int64_t columnInt64(int index) const;
  bool columnIsNull(int index) const;

  void reset();

 private:
  sqlite3_stmt* stmt_ = nullptr;
};

// RAII 事务：构造时 BEGIN IMMEDIATE，析构时若未 commit() 则自动 ROLLBACK。
// repo_* 的每个写操作都应该用它把"业务表 + change_log"包进同一个事务。
class Transaction {
 public:
  explicit Transaction(sqlite3* db);
  ~Transaction();
  Transaction(const Transaction&) = delete;
  Transaction& operator=(const Transaction&) = delete;
  Transaction(Transaction&& other) noexcept;
  Transaction& operator=(Transaction&& other) noexcept;

  void commit();

 private:
  sqlite3* db_ = nullptr;
  bool active_ = false;
};

class Database {
 public:
  // 打开（必要时创建）path 处的 sqlite 文件，并设置 §14.2 约定的三个 pragma：
  // WAL / busy_timeout / foreign_keys。不在这里跑 migration——schema 迁移
  // 是 db/migrations.h 的职责，Database 只做纯粹的连接封装。
  static Database open(const std::string& path);

  Database(Database&& other) noexcept;
  Database& operator=(Database&& other) noexcept;
  Database(const Database&) = delete;
  Database& operator=(const Database&) = delete;
  ~Database();

  Statement prepare(std::string_view sql);
  Transaction begin();

  // 自增主键表（play_history）插入后取 rowid，以及批量 DELETE/UPDATE 后取受影响
  // 行数。放在 Database 上而不是让 repo_* 自己 `SELECT last_insert_rowid()`，
  // 是为了守住"repo_* 不直接碰 sqlite3 C API、也不为取元信息多开一次查询"。
  // 两者都是连接级状态，必须在对应语句执行后、同一连接上紧接着读。
  int64_t lastInsertRowId() const;
  int64_t changes() const;

  sqlite3* handle() const { return db_; }

 private:
  explicit Database(sqlite3* db) : db_(db) {}
  sqlite3* db_ = nullptr;
};

} // namespace yinxia::db
