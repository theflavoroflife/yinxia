#pragma once
#include "db/connection.h"

namespace yinxia::db {

// design.md §5.2 "迁移"：用 PRAGMA user_version 记录 schema 版本号。启动时
// 从当前版本开始，按 migrations/0xx_*.sql 的顺序逐步执行到目标版本，每一步
// 用单独的事务包住"执行 DDL + 更新 user_version"，失败就整体回滚——宁可
// 拒绝启动，也不要让应用带着一个"升到一半"的 schema 继续跑。
//
// 若数据库当前版本比本次编译内置的最新迁移版本还新（比如被更新版本的程序
// 打开过），一律抛 std::runtime_error 拒绝继续，避免旧代码在不认识的 schema
// 上做出破坏性操作。这个检查只看"当前版本 vs 编译内置的最新版本"，与下面
// targetVersion 参数无关——targetVersion 只控制"这次调用升到哪一步"，
// 主要是给测试用来验证中间状态，正常业务代码应该用不传参数的重载。

// 升级到指定的 targetVersion。targetVersion 小于等于当前版本时什么都不做
// （不支持降级）。
void migrate(Database& db, int targetVersion);

// 便捷重载：升到本次编译内置的最新版本。
void migrate(Database& db);

// 读取 PRAGMA user_version 的当前值。
int currentSchemaVersion(Database& db);

} // namespace yinxia::db
