#pragma once
#include <cstdint>
#include <optional>
#include <string>
#include <string_view>
#include <unordered_map>
#include <unordered_set>
#include <vector>

#include "db/connection.h"

namespace yinxia::db {

// design.md §5.2 tracks 表的一行。repo_tracks 对外一律用这个结构体，不把裸列
// 名/列序暴露给调用方；把它序列化成 JSON 是 ffi/ 的职责，不在这里做
// （design.md §3 分层原则：跨 FFI 的数据是 JSON，但核心内部不需要）。
struct TrackRecord {
  std::string id;
  std::string rootId;
  std::string path;
  std::optional<std::string> contentId;
  std::string title;
  std::string artist;
  std::string album;
  std::string albumArtist;
  std::optional<int64_t> trackNo;
  std::optional<int64_t> discNo;
  std::optional<int64_t> year;
  std::optional<std::string> genre;
  int64_t durationMs = 0;
  std::optional<int64_t> bitrate;
  std::optional<int64_t> sampleRate;
  std::optional<int64_t> channels;
  std::optional<std::string> format;
  int64_t size = 0;
  int64_t mtime = 0;
  std::optional<std::string> coverId;
  std::optional<std::string> sourceId;
  std::optional<std::string> remoteId;
  int64_t addedAt = 0;
  int64_t rev = 0;
  int64_t updatedAt = 0;
  std::string deviceId;
  std::optional<int64_t> deletedAt;
  std::optional<std::string> locator;
};

// scan/ 流水线的 commit 阶段（design.md §6.1）产出的一行，喂给 upsertFromScan。
// 不含 id/rev/addedAt/updatedAt/deviceId/deletedAt——这几个字段的生成规则是
// repo_tracks 自己的职责（是否复用已有行、rev 如何递增），不该由调用方猜。
struct ScanTrackInput {
  std::string rootId;
  std::string path;
  std::optional<std::string> contentId;
  std::string title;
  std::string artist;
  std::string album;
  std::string albumArtist;
  std::optional<int64_t> trackNo;
  std::optional<int64_t> discNo;
  std::optional<int64_t> year;
  std::optional<std::string> genre;
  int64_t durationMs = 0;
  std::optional<int64_t> bitrate;
  std::optional<int64_t> sampleRate;
  std::optional<int64_t> channels;
  std::optional<std::string> format;
  int64_t size = 0;
  int64_t mtime = 0;
  std::optional<std::string> coverId;
  std::optional<std::string> sourceId;
  std::optional<std::string> remoteId;
};

// 按 (rootId, path) 查找：
//   - 已存在（含之前被软删的行——ux_tracks_root_path 唯一索引不看 deleted_at）
//     ——复用原 id，rev+1，覆盖其余列，顺带把 deleted_at 清回 NULL（文件复现等于
//     撤销之前的墓碑）；
//   - 不存在——生成新 UUIDv7 id，rev=0，added_at=updated_at=now。
// 两种情况都在同一次调用里追加对应的 change_log upsert 行（design.md §14.2
// "同一事务"约定）；调用方负责开好外层事务，这个函数本身不 begin/commit。
// 返回最终的 track id。
std::string upsertFromScan(Database& db,
                            const ScanTrackInput& input,
                            int64_t now,
                            std::string_view deviceId);

// 从对端同步的 Google Drive `catalog.yxs` 直接导入一条远端曲目元数据（不写 change_log、
// 不覆盖本机已有的 cover_id）。若 (rootId, path) 已存在存活行且 (size, mtime, locator)
// 完全一致则跳过并返回 false；当 allowRevive 为 false 且该行已被软删除时也跳过并返回 false，
// 防止过时/同版本清单复活本机刚刚删掉的曲目。新建或更新后返回 true。调用方负责开外层事务。
bool upsertFromCatalog(Database& db,
                       const ScanTrackInput& input,
                       std::string_view locator,
                       int64_t now,
                       std::string_view deviceId,
                       bool allowRevive = true);

// 把 rootId 下仍然存活（deleted_at IS NULL）、但这次扫描没有看到的 track 全部
// 标记为已删除（deleted_at=now，rev+1），并在 writeChangelog 为 true 时追加 change_log
// delete 行（从对端 catalog.yxs 同步删除时传 false，避免产生同步回声）。
// 返回被标记的 track id 列表，供调用方（scan/ 或将来的 cover/ 清理逻辑）据此清理
// 封面缓存引用（design.md §6.1 "删除：文件不存在 → deleted_at 打墓碑 + 清理封面
// 引用"——封面清理不是这个函数的职责，这里只给出受影响的 id）。
std::vector<std::string> softDeleteMissing(Database& db,
                                            std::string_view rootId,
                                            const std::unordered_set<std::string>& seenPaths,
                                            int64_t now,
                                            std::string_view deviceId,
                                            bool writeChangelog = true);

// 按 id 查单条，含已软删的行（deleted_at 不作为过滤条件——是否要把软删行
// 隐藏起来，交给调用方按业务场景自己判断）。查不到返回 std::nullopt。
std::optional<TrackRecord> getById(Database& db, std::string_view id);

// 按一批 id 查询。每首曲目最多返回一次，顺序由调用方决定，含已软删的行。
std::vector<TrackRecord> getByIds(Database& db, const std::vector<std::string>& ids);

// FR-1.9 手动编辑标签要改的那几列。三态和 meta::TagEdit 一致：nullopt = 不动，
// 有值 = 改成它；字符串空串 / 数字 0 = 清掉（库里落 NULL / 空串）。
// 不直接用 meta::TagEdit 是为了不让 db/ 依赖 meta/。
struct TagFields {
  std::optional<std::string> title;
  std::optional<std::string> artist;
  std::optional<std::string> album;
  std::optional<std::string> albumArtist;
  std::optional<std::string> genre;
  std::optional<int64_t> trackNo;
  std::optional<int64_t> discNo;
  std::optional<int64_t> year;
};

// 把 [fields] 合进 tracks 行：只动给出的列，rev+1、刷新 updated_at / device_id，
// 追加一条 change_log upsert（快照带改后的标签列）。[newSize] / [newMtime]
// 是文件被改写后的大小 / mtime（unix 秒），文件没动就传 nullopt——不然下次
// 扫描会把这首当成「文件变了」再解析一遍，结果一样但白读一次文件。
// 返回写入后的 rev。曲目不存在抛 std::runtime_error。调用方开事务。
int64_t updateTags(Database& db,
                   std::string_view id,
                   const TagFields& fields,
                   std::optional<int64_t> newSize,
                   std::optional<int64_t> newMtime,
                   int64_t now,
                   std::string_view deviceId);

// 按 (source_id, remote_id) 软删**仍然存活**的行，并各自追加一条 change_log
// delete 行（同 softDeleteMissing 的约定）。这是「下载即入库」的逆操作：
// 只有从曲源下载落盘的行才带这两个字段（importToLibrary 填的，见 §6.5），
// 用户自己扫描进来的文件 source_id 是 NULL，不会被误伤。返回被标记的 id。
// 没有匹配（曲目没入过库、或已经是墓碑）返回空表，不抛异常。
std::vector<std::string> softDeleteBySource(Database& db,
                                             std::string_view sourceId,
                                             std::string_view remoteId,
                                             int64_t now,
                                             std::string_view deviceId);

// scan/ 增量比对（design.md §6.1 流水线第二段）用的轻量投影：只取 diff 需要的
// 四列。不复用 queryPage 是因为那边要拼完整 TrackRecord——一万首曲目各构造
// 二十来个字段（含若干 optional<string>）的开销，放在"二次启动仅 stat、< 3s"
// 的目标下不划算。
//
// 返回 path -> entry 的哈希表，含已软删的行（deleted=true）：文件复现时要能认
// 出"这条墓碑该复活"，而不是当成全新文件再插一行——ux_tracks_root_path 唯一
// 索引也不允许那么干。
struct ScanIndexEntry {
  std::string id;
  int64_t size = 0;
  int64_t mtime = 0;
  bool deleted = false;
};

std::unordered_map<std::string, ScanIndexEntry> loadScanIndex(Database& db,
                                                              std::string_view rootId);

enum class TrackSortField { kAddedAt, kTitle, kArtist, kAlbum, kDurationMs, kRandom };

struct TrackFilter {
  bool dedupe = false;
  std::optional<std::string> rootId;
  // 按音乐来源类型筛选（local / gdrive / webdav / synology / icloud / baidu），
  // 支持 "!<kind>" 排除某个来源（如 "!synology" 排除群晖）。与 rootId 可独立使用，
  // 同一来源挂了多个目录时能一次性合并筛选。
  std::optional<std::string> sourceKind;
  // v1 的朴素子串匹配：对 title/artist/album 做 LIKE '%search%'，不做大小写/
  // 全半角/拼音归一化，也不转义 search 里本身的 '%'/'_' 通配符——先满足"能搜到"，
  // 真正的全文检索/排序相关性留给后续按需引入 FTS5（third_party/sqlite 已经
  // 编了 SQLITE_ENABLE_FTS5，但 schema 还没建对应的虚表）。
  std::optional<std::string> search;
  // 专辑/艺术家详情页（§7.2）的**精确**过滤（= 匹配，不是 LIKE）：专辑身份是
  // (albumArtist, album) 组合（§5.2，与 queryAlbums 的分组一致），artist 则与
  // queryArtists 的分组键一致。三个键各自独立生效，调用方自己决定过滤强度——
  // 详情页两个都给，将来若有"同名专辑合视图"只给 album 也能用。
  // 注意：值可以是空串（"未知专辑/未知艺术家"那一堆）。optional 的语义是
  // "没给这个键"，恰好把"没给"和"给了个空"区分开。
  std::optional<std::string> albumArtist;
  std::optional<std::string> album;
  std::optional<std::string> artist;
};

struct TrackSort {
  TrackSortField field = TrackSortField::kAddedAt;
  bool descending = true;
  // 仅当 field == kRandom 时生效：由前端传入当天 0 点时间戳，保证同一天内分页稳定、
  // 跨天自动换一套顺序（与网页端 CloudLibraryStore 的哈希算法完全一致）。
  int64_t seed = 0;
};

struct TrackPage {
  int64_t total = 0;
  std::vector<TrackRecord> items;
};

// design.md §4.2 library.tracks.query 的核心实现：只返回 deleted_at IS NULL 的
// 行（墓碑不出现在列表里）。total 是满足 filter 的总数，不受 offset/limit 影响，
// 供前端算分页。
TrackPage queryPage(Database& db,
                     const TrackFilter& filter,
                     const TrackSort& sort,
                     int64_t offset,
                     int64_t limit);

// 返回本曲及同组来源，按有效缓存、根优先级、码率和 id 排序。
std::vector<TrackRecord> alternates(Database& db, std::string_view trackId);

} // namespace yinxia::db
