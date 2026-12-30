#pragma once
#include <cstdint>
#include <optional>
#include <string>
#include <string_view>
#include <vector>

#include "db/connection.h"
#include "sync/apply.h"
#include "sync/change.h"
#include "sync/crypto.h"
#include "util/json.h"

namespace yinxia::sync {

// 投递箱协议的文件层（design.md §19.10.1 / §19.10.2 / §19.10.5 / §19.10.6 /
// §19.10.8）：把本机 change_log 打成加密的分段 / 快照，把别的设备的分段 / 快照解开来
// 合进本机库，外加 device / cursors 两个小文件的封装。
//
// 这里**不碰网络也不碰文件系统**——读写哪个同步位置、列目录、删旧文件都是 Dart
// （features/sync/mailbox_engine.dart）的事；这一层只认「作者 + 文件名 + 字节」。
// 读写文件在 Dart、加密和合并在核心，两边各管一半，谁也不用替对方兜底。
//
// 每个文件的明文都是 NDJSON（加密成 .yxs，格式见 crypto.h）：
//   第 1 行  头 {"kind":"segment"|"snapshot","author":"<deviceId>","createdAt":<ms>,
//               "app":"0.2.0","schema":1}，分段再带 from / to，快照再带 upTo
//   第 2 行起  每行一个 Change（changeToJson 原样），按 seq 升序
// AAD = libraryId + "\n" + 作者 deviceId + "\n" + 文件名。
//
// 同步位置上每个设备目录只有它自己写（§19.10.1），所以这些文件写出去之后从不
// 改写，只可能被作者删掉（合进快照时）。读的一方因此可以放心乱序、重复、跳着读。

using db::Database;

inline constexpr int64_t kMailboxSchema = 1;
inline constexpr int64_t kSegmentDefault = 500;
inline constexpr int64_t kSegmentMax = 500;
inline constexpr int64_t kSnapshotHistoryKeep = 5000;
inline constexpr int64_t kSnapshotDeleteKeepMs = 180LL * 24 * 60 * 60 * 1000;
// §19.10.5：老用户第一次启用时，change_log 里超过这个行数就先发快照。
inline constexpr int64_t kFirstPublishSnapshotRows = 2000;

// 一台设备在一个同步库里的身份和密钥。密钥只在内存里（CoreContext），每次启动由
// Dart 从系统安全存储取出来交进来（sync.key.set）。
struct Mailbox {
  SyncKey key;
  std::string libraryId;
  std::string deviceId;
  std::string appVersion; // 写进文件头的 "app"，只给人看
};

// ---- 分段 / 快照 ----

std::string segmentName(int64_t from, int64_t to); // seg-<from:012>-<to:012>.yxs
std::string snapshotName(int64_t upTo);            // snap-<upTo:012>.yxs

struct Segment {
  std::string name; // seg-<from:012>-<to:012>.yxs
  std::string data; // .yxs 字节
  int64_t from = 0; // 这一批真实的首尾 seq（中间有被过滤掉的空洞没关系）
  int64_t to = 0;
  int64_t count = 0; // 0 = afterSeq 之后没有可发布的行，name / data 为空
};

// change_log 里 seq > afterSeq 的可发布变更，最多 limit 条（1..500）。
// excludeEntities 不出这些实体（Dart 按 sync.shareHistory 传 ["history","playstate"]）。
// 「可发布」= 同步实体 − 仅本机歌单及其条目（§19.10.5 的双保险）− 任何接收方都
// 应用不了的残行（收藏 / 进度没有曲目 hint、历史没有引用、歌单 / 条目 upsert 缺必填
// 键——一条 failed 就会让接收方整份回滚、卡在这个作者上，所以宁可不发）。
Segment buildSegment(Database& db,
                     const Mailbox& mb,
                     int64_t afterSeq,
                     int64_t limit,
                     const std::vector<std::string>& excludeEntities = {});

struct Snapshot {
  std::string name; // snap-<upTo:012>.yxs
  std::string data;
  int64_t upTo = 0;
  int64_t count = 0;
};

// seq ≤ upTo 的最终状态：每个 (entity, entity_id) 只留 seq 最大的一条；历史只留最近
// kSnapshotHistoryKeep 条；删除只留 kSnapshotDeleteKeepMs 内的。另外不带「接收方可能
// 应用失败」的行：buildSegment 那一类残行，加上历史没有 trackRef（接收方解析不出
// hint 就是 failed）、所属歌单在来源这边已经删掉的条目（接收方报 playlist not found）
// ——一条失败就会让整份快照回滚，新设备永远加不进来。排除掉全部实体时照样产出
// 只有头的一份，接收方的游标要对齐到 upTo。
Snapshot buildSnapshot(Database& db,
                       const Mailbox& mb,
                       int64_t upTo,
                       const std::vector<std::string>& excludeEntities = {});

struct IngestResult {
  ApplyReport report; // failed > 0：整批（含游标）已经回滚
  int64_t from = 0;   // 头里的 from（快照为 0）
  int64_t to = 0;     // 头里的 to / upTo；成功时该作者的游标推到这里
  int64_t total = 0;  // 文件里的变更行数
  int64_t skipped = 0; // seq 不大于已有游标、这次没再应用的行数
};

// 解开并合进本机库一个分段或快照。[author] 是它所在目录的名字，[name] 是文件名，
// 两个都进 AAD。解不开抛 CryptoError（FFI 翻成 tampered）；头的 author 和入参不一致、
// 头不合法抛 invalid_arg。只应用 seq > sync_peers[author].last_seq 的行；游标和变更在
// 同一个事务里推进，requireComplete 语义：有 failed 就一起回滚。
IngestResult ingest(Database& db,
                    const Mailbox& mb,
                    std::string_view author,
                    std::string_view name,
                    std::string_view blob);

// ---- device.yxs / cursors.yxs ----

// 封装本机的元信息文件。name 只能是 device.yxs、cursors.yxs 或 catalog.yxs，
// 头的 kind 由它决定（catalog.yxs 供静态网页端读 Drive 曲库清单，design.md §24.2）。
std::string sealMeta(const Mailbox& mb, std::string_view name, const Json& body);

// 解开某个作者的元信息文件，返回第二行那个对象。头的 kind 必须和 name 对得上。
Json openMeta(const Mailbox& mb,
              std::string_view author,
              std::string_view name,
              std::string_view blob);

// ---- 发布进度（每个同步位置一个）----

// meta 键 sync_pub_cursor:<accountId>：已经发布到该位置的本机 change_log 最大 seq。
// 只增不减由调用方保证（发布成功才写）；rotateDeviceId / 重新创建同步库时整体清零。
inline constexpr std::string_view kMetaPubCursorPrefix = "sync_pub_cursor:";
int64_t getPublishCursor(Database& db, std::string_view accountId);
void setPublishCursor(Database& db, std::string_view accountId, int64_t seq); // 不开事务
int64_t clearPublishCursors(Database& db); // 返回清掉的条数

// 同步库 id（meta 键 sync_library_id）：sync.key.set 写入，只是让设置页知道本机
// 属于哪个库，密钥本身不落盘。
inline constexpr std::string_view kMetaLibraryId = "sync_library_id";

// ---- 对端（sync_peers 表）----

struct PeerRecord {
  std::string deviceId;
  std::string name;
  std::string platform;
  int64_t lastSeq = 0;     // 本机读到了它发布流的哪里
  int64_t ackedSeq = 0;    // 它读到了本机发布流的哪里（来自它的 cursors.yxs）
  int64_t lastSeenAt = 0;  // 它 device.yxs 里的 lastSeenAt
  bool hidden = false;
  // 本机在哪些同步位置（账号 id）上见过它的目录（§19.14「<设备> 只出现在 <位置>」）。
  // 由 Dart 引擎每轮整份替换；空 = 不知道。
  std::vector<std::string> locations;
};

// 按 device_id 升序。hidden 的也在里面，由 UI 决定显不显示。
std::vector<PeerRecord> listPeers(Database& db);

struct PeerInfo {
  std::string deviceId;
  std::optional<std::string> name;
  std::optional<std::string> platform;
  std::optional<int64_t> lastSeenAt;
  std::optional<int64_t> ackedSeq;
  // 给了就整份替换 PeerRecord::locations（空数组也算给了：清掉）。
  std::optional<std::vector<std::string>> locations;
};

// 有则更新（只覆盖给了值的字段），没有则建一行。不改变 last_seq。不开事务。
void touchPeer(Database& db, const PeerInfo& info);
void setPeerHidden(Database& db, std::string_view deviceId, bool hidden);
// 从本机对端台账里彻底删掉这一行（清理旧设备云端目录成功后用）。
void removePeer(Database& db, std::string_view deviceId);

// ---- 换设备 id ----

struct RotatedDevice {
  std::string previous;
  std::string deviceId;
};

// meta 的 device_id 换成新的 UUIDv7，旧的记进 sync_retired_devices，所有发布进度清零，
// 旧身份的接力行（now_playing，§21.2）删掉。
// 调用方（CoreContext）负责把自己缓存的 deviceId 换成返回值。不开事务。
// 用途见 §19.10.5：库从旧备份还原后 seq 倒退了，旧目录里的分段比本机的新。
RotatedDevice rotateDeviceId(Database& db);
std::vector<std::string> retiredDeviceIds(Database& db);

// change_log 里同步实体的行数（「老用户第一次启用」要先发快照的那个判断用）。
int64_t syncLogRows(Database& db);

} // namespace yinxia::sync
