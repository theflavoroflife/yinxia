#pragma once
#include <optional>
#include <cstdint>
#include <string>
#include <string_view>

#include "db/connection.h"
#include "util/json.h"

namespace yinxia::db {

// 跨设备身份（design.md §5.1「跨端身份」）。tracks.id 是本机 UUIDv7，同一首歌
// 在另一台设备上是另一个 id，所以收藏 / 歌单项要跟着同步流水走，身上得带一个
// 两边都认得的身份。两种形态：
//
//   track_ref 列（字符串，给人和日志看）：
//     cid:<hex>                         content_id（文件 SHA-256，最可靠；扫描暂不计算，预留）
//     src:<source_id>:<remote_id>       在线曲目（下载来的），跨端最稳
//     fp:<album_artist>|<album>|<title>|<round(sec)>   指纹兜底
//   track hint（JSON 对象，随同步 payload 走）：字段拆开的
//     {contentId, sourceId, remoteId, title, artist, album, albumArtist, durationMs}
//     远程根的曲目另带 {rootId, path}（§19.10.7）
//   接收方直接按字段做匹配，不用把全库每一行的 ref 拼出来比字符串。
//
// 四级匹配（resolveTrack）：root_id + path（只对远程根的曲目，第零级，§19.10.7）
// → content_id → source_id + remote_id → 指纹（album_artist + album + title +
// 时长 ±2s）。都不中返回 nullopt，由调用方决定是记成「不可用条目」还是挂起等
// 下次（sync/apply.h）。
//
// 远程根（WebDAV / Google Drive）的文件不下载整首、不算 content_id，跨设备身份是
// root:<rootId>:<path>：根的定义本身会同步（§19.10.7），两边的 root id 相同。本地根
// 的曲目不出 root: ——别的设备上没有那个根，出了也对不上。

// 本机曲目 [trackId] 的 track_ref；曲目不存在（或已打墓碑）返回 nullopt。
std::optional<std::string> trackRefOf(Database& db, std::string_view trackId);

// 本机曲目 [trackId] 的 hint 对象；曲目不存在（或已打墓碑）返回 nullopt。
std::optional<Json> trackHintOf(Database& db, std::string_view trackId);

// 接收方：按 [hint] 在本机库里找回自己的 track id。hint 不是对象、或三级都
// 不中，返回 nullopt。
std::optional<std::string> resolveTrack(Database& db, const Json& hint);

// 曲库内的多源分组键（design.md §19.9）。和跨设备 track_ref 分开：group_key
// 会在扫描/编辑标签时更新，用于选源与列表去重。
std::string groupKeyOf(std::optional<std::string_view> sourceId,
                       std::optional<std::string_view> remoteId,
                       std::optional<std::string_view> contentId,
                       std::string_view albumArtist,
                       std::string_view artist,
                       std::string_view album,
                       std::string_view title,
                       int64_t durationMs);

// 打开旧库时分批补齐迁移 005 预留的 group_key。可重复调用，只改 NULL 行。
int64_t backfillGroupKeys(Database& db, int64_t batchSize = 500);

} // namespace yinxia::db
