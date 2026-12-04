#pragma once
#include <cstdint>
#include <optional>
#include <string>
#include <string_view>
#include <vector>

#include "db/connection.h"

namespace yinxia::db {

// design.md §5.2 playlists 表的一行。
struct PlaylistRecord {
  std::string id;
  std::string name;
  std::string sortKey;
  int64_t createdAt = 0;
  int64_t rev = 0;
  int64_t updatedAt = 0;
  std::string deviceId;
  std::optional<int64_t> deletedAt;
  bool localOnly = false; // §19.11 / D12：不写 change_log，不进任何分段 / 快照
};

// design.md §5.2 playlist_items 表的一行。track_id 指向本地 tracks 表，曲目被
// 物理删除时 ON DELETE SET NULL 会把它清空；track_ref 是跨设备/跨曲源场景下
// 用来兜底定位原曲的字符串（content_id 或 source:remote_id），两者至少有一个
// 非空，由 addItem 的参数约束保证。
struct PlaylistItemRecord {
  std::string id;
  std::string playlistId;
  std::optional<std::string> trackId;
  std::optional<std::string> trackRef;
  std::string sortKey;
  int64_t addedAt = 0;
  int64_t rev = 0;
  int64_t updatedAt = 0;
  std::string deviceId;
  std::optional<int64_t> deletedAt;
};

// 新建一个歌单。sortKey 由调用方传入（通常用 fractional_index::keyAfter(当前
// 列表最后一个 sort_key) 算出）——repo_playlists 不负责决定歌单在列表里的排序
// 位置，和 repo_tracks 对 rev/updated_at 的处理原则一致（由调用方提供，内部不猜）。
// localOnly=true 的歌单不写 change_log（§19.11）。
std::string createPlaylist(Database& db,
                            std::string_view name,
                            std::string_view sortKey,
                            int64_t now,
                            std::string_view deviceId,
                            bool localOnly = false);

// 改名；不动 sort_key。playlistId 若查不到，视为调用方的逻辑错误，抛
// std::runtime_error，而不是静默地什么都不做。仅本机歌单只改业务表。
void renamePlaylist(Database& db,
                     std::string_view playlistId,
                     std::string_view newName,
                     int64_t now,
                     std::string_view deviceId);

// 把歌单在列表里的排序位置挪到新的 sort_key（对应前端的拖拽排序）。
void movePlaylist(Database& db,
                   std::string_view playlistId,
                   std::string_view newSortKey,
                   int64_t now,
                   std::string_view deviceId);

// 软删除歌单本身。不级联软删 playlist_items——schema 里的外键是 ON DELETE
// CASCADE，那是物理删除时的清理方式；软删的语义是否要连带处理歌单项，交给
// 调用方按场景决定，这里保持和 repo_tracks::softDeleteMissing 一致的最小职责。
void deletePlaylist(Database& db,
                     std::string_view playlistId,
                     int64_t now,
                     std::string_view deviceId);

std::optional<PlaylistRecord> getPlaylistById(Database& db, std::string_view id);

// 按 sort_key 升序列出所有存活（deleted_at IS NULL）的歌单，对应 design.md
// §4.2 的歌单列表接口。
std::vector<PlaylistRecord> listPlaylists(Database& db);

// 往歌单里加一首曲目。trackId/trackRef 至少给一个，两者都为空是调用方的参数
// 错误，抛 std::invalid_argument（同 fractional_index 对非法参数的处理方式）。
std::string addItem(Database& db,
                     std::string_view playlistId,
                     std::optional<std::string_view> trackId,
                     std::optional<std::string_view> trackRef,
                     std::string_view sortKey,
                     int64_t now,
                     std::string_view deviceId);

// 软删除单条歌单项（从歌单里移除一首歌，但保留历史、可撤销）。
void removeItem(Database& db,
                std::string_view itemId,
                int64_t now,
                std::string_view deviceId);

// 拖拽重排单条歌单项的位置。
void moveItem(Database& db,
              std::string_view itemId,
              std::string_view newSortKey,
              int64_t now,
              std::string_view deviceId);

// 按 sort_key 升序列出某歌单下所有存活的曲目项，对应 design.md §4.2 的歌单
// 详情接口。
std::vector<PlaylistItemRecord> listItems(Database& db, std::string_view playlistId);

// §19.11「仅本机」开关。返回歌单 id：
//   · localOnly=true：标 local_only=1，写一条 op=detach 的 change_log（这是它最后
//     一条会被发布的变更），别的设备收到后把同 id 的歌单也标成仅本机；
//   · localOnly=false：按 §19.11「仅本机 → 同步」——新建一个 id 的歌单（同名、
//     同 sort_key、同 created_at），把存活的条目逐个复制过去（新 id，track_ref /
//     sort_key 照抄），再物理删掉旧行，最后按「新建歌单」的规矩写 change_log。
//     返回的是**新 id**，调用方要用它替换手里旧 id。
std::string setPlaylistLocalOnly(Database& db,
                                 std::string_view playlistId,
                                 bool localOnly,
                                 int64_t now,
                                 std::string_view deviceId);

} // namespace yinxia::db
