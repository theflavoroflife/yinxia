#pragma once
#include <cstdint>
#include <string>
#include <string_view>
#include <vector>

#include "db/connection.h"
#include "sync/change.h"

namespace yinxia::sync {

using db::Database;

struct PullResult {
  std::vector<Change> changes; // 按 seq 升序
  int64_t nextSeq = 0;         // 最后一条的 seq；没有新变更时 = afterSeq（游标可以安全前移）
  int64_t latestSeq = 0;       // 全局最大 seq（不管实体过滤），给 UI 显示「落后多少」
};

// design.md §6.7 的拉取：seq > afterSeq 的变更，最多 limit 条（1..500）。
//   entities      只出这些实体的行；空 = kSyncEntities（L1 的三张表）
//   excludeDevice 跳过这个设备的变更——服务器回给推送者时，把它自己刚推的
//                 那些省掉（它本地早就有了）
// 客户端拿本机 change_log 当推送队列时也用它（afterSeq = push 游标）。
PullResult pullChanges(Database& db,
                       int64_t afterSeq,
                       int64_t limit,
                       const std::vector<std::string>& entities = {},
                       std::string_view excludeDevice = {});

int64_t latestSeq(Database& db);

} // namespace yinxia::sync
