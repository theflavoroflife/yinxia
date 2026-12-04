#pragma once
#include <cstdint>
#include <optional>
#include <string>
#include <string_view>
#include <vector>

#include "db/connection.h"
#include "sync/change.h"

namespace yinxia::sync {

using db::Database;

// design.md §6.7：把一批远端变更合进本机库（LWW）。客户端和服务器用的是同一个
// 函数——星型拓扑里只有「客户端 ↔ 服务器」一种合并关系，两边都拿对方的变更
// 和自己的行比 updated_at / device_id（sync/change.h 的 compareVersions）。
//
// 两端的差别只在 ApplyOptions::echoToLog：
//   - 客户端（false）：只改业务表，**不写**本机 change_log——写进去会被下一次
//     推送原样推回服务器，来回打转；
//   - 服务器（true）：赢了 / 新增的变更原样追加进自己的 change_log（保留来源
//     设备的 rev / updated_at / device_id / payload），别的客户端才能拉到。
//     推送方重复推同一条（同 entity + entity_id + device_id + rev）直接判重复。
//
// 身份：playlists / playlist_items 的 id 是 UUIDv7，跟着变更走，两边一样；
// favorites 的 entity_id 是来源设备的 track_id，本机对不上，所以每条收藏变更
// 的 payload 都带 track hint，靠 db/track_identity.h 的三级匹配找回本机的行。
// 本机库里还没有那首歌时进挂起队列（sync_pending 表），retryPending 再试。

enum class ApplyStatus {
  kApplied,    // 落库了
  kStale,      // 本机的行更新（或同一时刻但 device_id 更大），远端的输了
  kDuplicate,  // 同一条变更已经有过了（幂等重推）
  kUnresolved, // 收藏 / 歌单项指向的曲目本机库里没有，进了挂起队列
  kFailed,     // 形状不对、歌单不存在……看 error
};
const char* toString(ApplyStatus s);

struct ApplyOutcome {
  size_t index = 0; // 在入参 changes 里的下标
  ApplyStatus status = ApplyStatus::kApplied;
  std::string entityId;
  std::string error; // 只有 kFailed 才有
};

struct ApplyOptions {
  bool echoToLog = false;
  // 非空时在同一个事务里写进 pull 游标（见下）：变更落库和游标推进要么都成
  // 要么都不成，不然崩在中间就会跳过一段变更。
  std::optional<int64_t> pullCursor;
  // 服务器 / hub 语义：解析不出曲目的变更也算 applied（它自己没有这首也要
  // 转发给别的客户端）。备份导入要回声但想如实报 unresolved，所以和回声分开。
  bool serverMode = false;
  // 网络客户端拉取整页时，出错则回滚这一页，保留原游标供重试。
  bool requireComplete = false;
  // 投递箱拉取（§19.10.6）：这批变更来自哪个设备目录、读到它的第几条。非空时
  // 在同一个事务里把 sync_peers[deviceId].last_seq 往前推到 seq（只增不减）——
  // 变更落库和游标推进要么都成要么都不成，requireComplete 回滚时它也不动。
  struct PeerCursor {
    std::string deviceId;
    int64_t seq = 0;
  };
  std::optional<PeerCursor> peerCursor;
};

struct ApplyReport {
  int64_t applied = 0;
  int64_t stale = 0;
  int64_t duplicate = 0;
  int64_t unresolved = 0;
  int64_t failed = 0;
  std::vector<ApplyOutcome> outcomes; // 和入参一一对应
};

// 整批一个事务。默认只把出错的条目标为 kFailed；requireComplete 为真时，
// 任何 kFailed 都回滚整批。调用方不要自己开事务。
ApplyReport applyChanges(Database& db,
                         const std::vector<Change>& changes,
                         const ApplyOptions& opts = {});

// 挂起队列：把还没解析出曲目的变更再过一遍三级匹配，能落地的落地。
// 返回这次落地（含 stale / duplicate——行早已是新状态也算解决了）的条数。
// 每次同步后和每次扫描完成后调一次。
int64_t retryPending(Database& db);
int64_t pendingCount(Database& db);

// 根的墓碑（design.md §19.10.7，迁移 007 的 sync_root_tombstones）。roots 行是物理
// 删除的，所以「这个根已经删了」另记一笔：applyRoot 用它挡住别的设备更早的改名，
// library.removeRoot 删一个正在同步的远程根时写。调用方必须在写事务里。
struct RootTombstone {
  int64_t updatedAt = 0;
  std::string deviceId;
  int64_t rev = 0;
};
std::optional<RootTombstone> rootTombstone(Database& db, std::string_view rootId);
// 已有墓碑且它比 [updatedAt, deviceId] 新时不覆盖。返回是否写了。
bool buryRoot(Database& db,
              std::string_view rootId,
              int64_t updatedAt,
              std::string_view deviceId,
              int64_t rev);
void digUpRoot(Database& db, std::string_view rootId); // 根又回来了（比墓碑新的 upsert）

// 游标（meta 表）。v1 只配对一台服务器，所以不按服务器分键：
//   pull_cursor  已经应用的、服务器 change_log 的最大 seq
//   push_cursor  已经推给服务器的、本机 change_log 的最大 seq
inline constexpr std::string_view kMetaPullCursor = "sync_pull_cursor";
inline constexpr std::string_view kMetaPushCursor = "sync_push_cursor";
int64_t getPullCursor(Database& db);
int64_t getPushCursor(Database& db);
void setPullCursor(Database& db, int64_t seq); // 不开事务
void setPushCursor(Database& db, int64_t seq);
// 两个游标归零 + 清空挂起队列（换服务器 / 「重新同步」）。不动业务表。
void resetSyncState(Database& db);

} // namespace yinxia::sync
