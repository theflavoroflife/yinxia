#pragma once
#include <cstdint>
#include <optional>
#include <string>
#include <string_view>

#include "util/json.h"

namespace yinxia::sync {

// design.md §6.7：L1 同步里一条变更的线格式。change_log 的一行 = 一个 Change；
// 推送 / 拉取时原样走 JSON（camelCase，和其余 FFI 方法一致）。
//
// 只同步用户资料：favorites / playlists / playlist_items。change_log 里还有
// tracks 的行（扫描器写的），那是本机文件系统的镜像，另一台设备上路径和
// root 都对不上，L1 不搬它——pullChanges 默认只出 kSyncEntities 里的实体。
struct Change {
  int64_t seq = 0; // 来源那个库的 change_log 序号；接收方拿它只做幂等去重
  std::string entity;
  std::string entityId;
  std::string op; // "upsert" | "delete"
  int64_t rev = 0;
  int64_t updatedAt = 0; // unix 毫秒
  std::string deviceId;
  std::optional<Json> payload; // upsert 必带快照；delete 带定位用的最小信息
};

inline constexpr std::string_view kEntityFavorites = "favorites";
inline constexpr std::string_view kEntityPlaylists = "playlists";
inline constexpr std::string_view kEntityPlaylistItems = "playlist_items";

// pull / push 默认搬运的实体。
const std::vector<std::string>& syncEntities();
bool isSyncEntity(std::string_view entity);

Json changeToJson(const Change& c);
// 形状不对抛 std::runtime_error("invalid_arg: ...")——FFI 层会翻成 invalid_arg 码。
Change changeFromJson(const Json& j);

// design.md §6.7 的 LWW 裁决：updated_at 大者胜，相同则 device_id 字典序大者胜。
enum class Verdict { kRemoteWins, kLocalWins, kSame };
Verdict compareVersions(int64_t remoteAt,
                        std::string_view remoteDev,
                        int64_t localAt,
                        std::string_view localDev);

} // namespace yinxia::sync
