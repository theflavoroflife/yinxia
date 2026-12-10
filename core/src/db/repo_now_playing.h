#pragma once
#include <cstdint>
#include <optional>
#include <string>
#include <string_view>
#include <vector>

#include "db/connection.h"
#include "util/json.h"

namespace yinxia::db {

// design.md §21.2 的 now_playing 表：跨设备播放接力里「每台设备此刻在播什么」。
// 每个设备一行（主键是设备 id）。本机那一行由 nowplaying.set 在每次进度落库时
// 整行改写；别的设备的行由 nowplaying.merge 从它们的设备卡片（device.yxs）落进来。
// 一台设备的行只有它自己的卡片能改，新旧只比卡片里的 capturedAt。
//
// 这张表不进 change_log、不参与备份，删掉了也只是各台设备重新各报一次。
// 倍速按千倍整数存（rate_permille）：核心的 Statement 只绑整数和文本，全库也
// 没有浮点列，不为这一个值开先例。

// 队列最多带这么多首（§21.3）：卡片每轮同步都要重写一遍，不跟着播放队列无限长。
inline constexpr size_t kNowPlayingQueueMax = 20;

struct NowPlayingRecord {
  std::string deviceId;
  std::string name; // 设备名（卡片最外层的 name；本机那一行不填）
  std::string trackRef;
  Json trackHint = Json::object(); // 曲目身份（track_identity.h 的 hint）
  int64_t positionMs = 0;
  bool playing = false;
  int ratePermille = 1000;
  int64_t durationMs = 0;
  int64_t capturedAt = 0; // 这一行在作者那边写入的时刻（逻辑时钟）
  std::vector<Json> queue; // 从当前曲起的队列（曲目 hint，§21.3）
};

std::optional<NowPlayingRecord> getNowPlaying(Database& db, std::string_view deviceId);

// 全部行，按 device_id 升序。
std::vector<NowPlayingRecord> listNowPlaying(Database& db);

// 整行写入（有则全部覆盖）。不开事务。
void upsertNowPlaying(Database& db, const NowPlayingRecord& rec);

// 返回删掉的行数（0 / 1）。不开事务。
int64_t deleteNowPlaying(Database& db, std::string_view deviceId);

int64_t clearNowPlaying(Database& db);

// 行 <-> 设备卡片里 nowPlaying 的值（§21.3 的线格式；deviceId / name 不在里面，
// 卡片最外层另有 name）。fromJson：不是对象、或没有曲目 hint 时返回 nullopt；
// 其余字段缺了用缺省值，倍速夹到 [100, 10000]，队列只收对象、最多 [queueMax] 个。
Json nowPlayingToJson(const NowPlayingRecord& r);
std::optional<NowPlayingRecord> nowPlayingFromJson(const Json& j, size_t queueMax);

} // namespace yinxia::db
