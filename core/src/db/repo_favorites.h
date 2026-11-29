#pragma once
#include <cstdint>
#include <optional>
#include <string>
#include <string_view>
#include <vector>

#include "db/connection.h"

namespace yinxia::db {

// design.md §5.2 favorites 表的一行。注意这张表没有独立 id——track_id 既是主键
// 又是外键，所以 change_log 里这条记录的 entity_id 就是 track_id。
struct FavoriteRecord {
  std::string trackId;
  std::optional<std::string> trackRef;
  int64_t addedAt = 0;
  int64_t rev = 0;
  int64_t updatedAt = 0;
  std::string deviceId;
  std::optional<int64_t> deletedAt;
};

// 收藏一首曲目。track_id 是主键，所以这里是"先查后插/改"而不是
// INSERT OR REPLACE——需要读到旧 rev 才能 +1（同 repo_tracks::upsertFromScan）。
//   - 该曲目从没被收藏过：插入新行，rev=0，added_at=updated_at=now；
//   - 之前收藏着（deleted_at IS NULL）：rev+1，刷新 updated_at/track_ref，
//     added_at 保持不变（本来就在收藏列表里，位置不该跳动）；
//   - 之前取消过收藏（deleted_at 非空）：rev+1，清回 deleted_at，并且**刷新
//     added_at**——收藏列表按 added_at DESC 排，重新收藏是一次新的收藏行为，
//     用户期待它出现在最前面。这点和 repo_tracks 复活软删行时保留原 added_at
//     的取舍不同：那边 added_at 的语义是"入库时间"，这边是"收藏时间"。
// 返回写入后的 rev，方便调用方做乐观并发判断。
int64_t addFavorite(Database& db,
                     std::string_view trackId,
                     std::optional<std::string_view> trackRef,
                     int64_t now,
                     std::string_view deviceId);

// 取消收藏：软删除（deleted_at=now，rev+1），并追加一条 change_log delete 行。
// trackId 从没被收藏过时抛 std::runtime_error——和 repo_playlists 的其余改写
// 操作一致，把"对不存在的行做修改"当成调用方的逻辑错误而不是静默 no-op。
void removeFavorite(Database& db,
                     std::string_view trackId,
                     int64_t now,
                     std::string_view deviceId);

// 当前是否处于收藏状态（存在该行且 deleted_at IS NULL）。曾经收藏过又取消的
// 曲目返回 false。
bool isFavorite(Database& db, std::string_view trackId);

// 按 track_id 查单行，含已取消收藏的墓碑行（同 repo_tracks::getById 的约定：
// 要不要过滤墓碑由调用方按场景决定）。查不到返回 std::nullopt。
std::optional<FavoriteRecord> getFavorite(Database& db, std::string_view trackId);

// 按 added_at 倒序（最近收藏的在前）列出所有仍处于收藏状态的行。
// added_at 相同时用 track_id 兜底排序，保证结果稳定、可测。
std::vector<FavoriteRecord> listFavorites(Database& db);

} // namespace yinxia::db
