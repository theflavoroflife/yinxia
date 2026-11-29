#pragma once
#include <cstdint>
#include <optional>
#include <string>
#include <string_view>
#include <vector>

#include "db/connection.h"

namespace yinxia::db {

// design.md §5.2 的 play_history / play_state 两张表。
//
// 这两张表（连同 downloads）**不写 change_log**：它们是本机运行状态而不是
// 用户资料——播放历史跨设备合并的价值低、冲突成本高（同一首歌在两台设备上
// 各播一次该不该去重？按什么窗口？），play_state 的"上次播放位置"更是天然
// 属于单设备语义。§14.2 "每个写操作必须同时写 change_log" 的约定只覆盖
// tracks / playlists / playlist_items / favorites 这几张会同步的业务表。
// 这也是 schema 里这三张表没有 rev / deleted_at 字段的原因。

struct HistoryRecord {
  int64_t id = 0;                        // play_history.id，自增主键
  std::optional<std::string> trackId;    // 本地曲目被物理删除时会被置空
  std::optional<std::string> trackRef;   // content_id / source:remote_id，跨库兜底
  int64_t playedAt = 0;
  int64_t positionMs = 0;                // 这次播放停在哪（不是曲目总长）
  std::string deviceId;
};

struct PlayStateRecord {
  std::string trackId;
  int64_t positionMs = 0;
  int64_t updatedAt = 0;
  std::string deviceId;
};

// 追加一条播放记录，返回新行的自增 id。play_history 是只追加的流水表，同一首歌
// 播放多次就是多行——去重/聚合（"最近播放"要不要折叠同一首歌）是上层的展示
// 策略，不在这里提前决定。
// trackId / trackRef 至少给一个，两者都为空时抛 std::invalid_argument。
int64_t appendHistory(Database& db,
                       std::optional<std::string_view> trackId,
                       std::optional<std::string_view> trackRef,
                       int64_t playedAt,
                       int64_t positionMs,
                       std::string_view deviceId);

// 按 played_at 倒序（最近播放在前）分页列出。played_at 相同时用 id 倒序兜底，
// 保证同一毫秒内的多条记录顺序稳定、可测。
std::vector<HistoryRecord> listHistory(Database& db, int64_t offset, int64_t limit);

// 清空播放历史，返回实际删除的行数。
//   - before 为空：全清；
//   - before 非空：只删 played_at < before 的记录（用于"只保留最近 N 天"）。
// 这是物理删除——play_history 没有 deleted_at 字段，也不需要墓碑（不同步）。
int64_t clearHistory(Database& db, std::optional<int64_t> before);

// 记录/更新某首曲目的"上次播放到哪"。play_state 每首歌只有一行，不需要 rev，
// 所以这里直接用 INSERT ... ON CONFLICT DO UPDATE，不像 repo_favorites 那样
// 先查后写——没有要递增的版本号，就没有先读一次的必要。
void savePlayState(Database& db,
                    std::string_view trackId,
                    int64_t positionMs,
                    int64_t now,
                    std::string_view deviceId);

std::optional<PlayStateRecord> getPlayState(Database& db, std::string_view trackId);

// 清掉某首歌的播放位置（例如用户主动"从头播放"）。行不存在时是 no-op，不抛
// 异常——和 removeFavorite 不同：这里"没有记录"本来就等价于"位置为 0"，
// 不构成调用方的逻辑错误。
void clearPlayState(Database& db, std::string_view trackId);

} // namespace yinxia::db
