#pragma once
#include <cstdint>
#include <optional>
#include <string_view>

#include "db/connection.h"
#include "util/json.h"

namespace yinxia::db {

// design.md §5.2 change_log.op 的合法取值。用 enum class 而不是裸字符串，
// 避免调用方手滑传成不合法的值——到 TEXT 的映射只在 repo_changelog.cpp 内部
// 一处维护。
enum class ChangeOp { kUpsert, kDelete, kDetach }; // kDetach：仅本机歌单（§19.11）

// design.md §14.2：统一追加一条 change_log 记录。P1 的同步实现会直接读这张表，
// v1 阶段只负责正确写入。
//
// 约定（design.md §5.2 "时间与序号" / §14.2 表格下方的注记"每个写操作必须在
// 同一事务里同时写业务表和 change_log"）：
//   - 调用方必须把业务表的写入和这次 append() 包进同一个 Transaction——
//     本函数不开启也不提交事务，只是在调用方当前所在的连接上执行一条 INSERT。
//   - updatedAt 必须和同一事务里业务表那一行写入的 updated_at 用同一个值，
//     不要在这里重新取一次"现在"，否则两边时间戳可能出现几毫秒的偏差。
//   - rev 同理：由各 repo_* 自己算好（这一行新的单调递增值）后传进来，
//     repo_changelog 不负责生成 rev，只负责落库。
// payload 为空表示这条变更不附带快照（比如删除场景可能不需要）；非空时原样
// dump 成 JSON 字符串存进 TEXT 列。
void append(Database& db,
            std::string_view entity,
            std::string_view entityId,
            ChangeOp op,
            int64_t rev,
            int64_t updatedAt,
            std::string_view deviceId,
            const std::optional<Json>& payload = std::nullopt);

} // namespace yinxia::db
