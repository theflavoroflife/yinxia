#pragma once
#include <cstdint>
#include <string_view>

#include "db/connection.h"

namespace yinxia::sync {

// 同步用的逻辑时钟（design.md §19.10.9）。LWW 比的是 updated_at，而设备的系统
// 时间不可信：手机关机几天再开机可能慢几分钟，用户手调时区 / 日期也会倒拨。
// 一台时钟慢的设备写出来的变更，会被别的设备更「新」的变更永远压掉——哪怕它
// 其实是后发生的。
//
// 办法：每台设备给自己的写入一个**单调**的时间戳：max(系统时间, 上一次 + 1ms)。
// 对端的时间戳只在它落在本机系统时间 + 24h 以内时才把 floor 抬上去（防一台时钟
// 飞到 2099 年的设备把所有人拖到未来）。floor 存在 meta 里，和库一起走。
//
// 适用范围（§19.10.9）：收藏、歌单、歌单项、进度、根定义的 updated_at / rev。
// **不适用**：play_history.played_at（历史按真实时间排序，用户要看「上周听过的」）。
// 调用方必须在写事务里——nowMs 要写 meta。

inline constexpr std::string_view kMetaClockFloor = "sync_clock_floor";
inline constexpr int64_t kFutureToleranceMs = 24 * 60 * 60 * 1000;

/// 本机此刻的同步时间戳：max(系统毫秒, floor + 1)，并把结果写回 floor。
int64_t nowMs(db::Database& db);

/// 「现在」按同步时钟读一次，不写 floor（只读的方法用它，比如 nowplaying.list）。
/// 和别的设备写来的时间戳（capturedAt / updated_at）是同一个钟。
int64_t peekNowMs(db::Database& db);

/// 看到一个对端时间戳（apply 时对每条变更调用）。只在它比 floor 新、且不超过
/// 系统时间 + 24h 时抬 floor。
void observe(db::Database& db, int64_t remoteUpdatedAt);

} // namespace yinxia::sync
