#pragma once
#include <optional>
#include <string>
#include <string_view>

#include "db/connection.h"

namespace yinxia::db {

// design.md §5.2 meta 表：key-value 形式的库级元信息（device_id / library_uuid /
// abi_version …）。schema_version 不走这里——它是 PRAGMA user_version，由
// migrations.cpp 管理。
//
// 这张表不参与同步，也没有 rev/deleted_at，所以和 play_history 一样不写
// change_log（见 §14.2 的适用范围说明）。

std::optional<std::string> getMeta(Database& db, std::string_view key);

// upsert。meta 没有 rev 要递增，直接 ON CONFLICT DO UPDATE。
void setMeta(Database& db, std::string_view key, std::string_view value);

// 取本机设备 id；不存在就生成一个 UUIDv7 写回去再返回。
//
// device_id 要满足两个条件：一是跨进程稳定（同一个库每次打开拿到同一个值，
// 否则 change_log 里会出现一堆"幽灵设备"），二是和库绑定而不是和机器绑定
// （用户把 dataDir 整个拷到另一台机器上，那就是同一个设备的延续）。存在
// meta 表里正好同时满足这两点。
//
// 调用方负责事务边界：首次生成会写库。
std::string ensureDeviceId(Database& db);

// meta 里实际使用的 key，集中在这里避免各处拼字符串拼错。
inline constexpr std::string_view kMetaDeviceId = "device_id";
inline constexpr std::string_view kMetaLibraryUuid = "library_uuid";

} // namespace yinxia::db
