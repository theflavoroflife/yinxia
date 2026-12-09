#pragma once
#include <cstdint>
#include <optional>
#include <string>
#include <string_view>
#include <vector>

#include "db/connection.h"
#include "util/json.h"

namespace yinxia::db {

// design.md §5.2 roots 表：用户添加的音乐库根目录。
//
// 本地根（kind = 'local'）**不写 change_log**：根目录是本机路径（`D:\Music` 在另一台
// 机器上根本不存在），跨设备同步的是扫出来的 `tracks`，不是路径配置本身。这也是
// schema 里它没有 deleted_at 的原因——见 §14.2 的适用范围说明。
//
// 远程根（WebDAV / Google Drive，§19.6）反过来：别的设备得先知道这台设备挂了哪些
// 远程文件夹，才谈得上「授权后可播」。所以 kind≠local 且 sync_enabled=1 的根在
// 定义变化时写一条 `roots` 行（§19.10.7），rev 列随迁移 007 补上。凭证不跟着走：
// payload 只有账号提示（kind + identity），接收方按本机有没有这个账号决定
// ready 还是 needs_auth。

struct RootRecord {
  std::string id;
  std::string path;
  bool enabled = true;
  int64_t addedAt = 0;
  int64_t trackCount = 0; // 该根下存活（未软删）的曲目数，由 listRoots 填充
  std::string kind = "local";
  std::optional<std::string> accountId;
  std::optional<std::string> displayName;
  std::optional<std::string> locator;
  int64_t priority = 100;
  bool syncEnabled = false;
  std::string state = "ready";
  int64_t updatedAt = 0;
  int64_t lastScanAt = 0;
  int64_t rev = 0; // 已发布的版本数（§19.10.7）；本地根恒为 0
  std::string deviceId; // 最后一次发布这个定义的设备（LWW 用，§19.10.9）
};

// 添加一个根目录，返回新 id（UUIDv7）。
// path 已存在时**返回已有行的 id**而不是报错：重复添加同一个目录是用户的常见
// 误操作，等价于"什么都没发生"，没必要让 UI 处理一个 UNIQUE 冲突。
std::string addRoot(Database& db, std::string_view path, int64_t now);

// 删除一个根目录。roots 行总是被物理删除（"移除根目录"就是这个意思），
// `deleteTracks` 决定的是**这次删除要不要同步给其他设备**：
//   - true：先给该根下的曲目打墓碑（rev+1 + change_log delete），再删 roots 行。
//     本机的 tracks 行会随外键 ON DELETE CASCADE 一并物理消失，但 change_log
//     里的删除记录留着（那张表不引用 tracks），所以其他设备也会删掉自己的副本；
//   - false：直接删 roots 行，cascade 清掉本机的 tracks 行，不写曲目的 change_log。
//     语义是"我这台机器不再管理这个目录了"，别的设备保留自己的副本。
// 这里都不写 `roots` 实体自己的行：正在同步的远程根被移除时的那条 delete 和墓碑
// 由 FFI handler 在同一个事务里另写（要带上整份定义，而行已经删了，§19.10.7）。
// 之所以不能提供"删根但留着曲目"的选项：`tracks.root_id` 是 NOT NULL 外键，
// 墓碑行也必须挂在某个 roots 行上才能存在。
// rootId 不存在时抛 std::runtime_error。
void removeRoot(Database& db,
                std::string_view rootId,
                bool deleteTracks,
                int64_t now,
                std::string_view deviceId);

// 启用/停用一个根（停用的根不参与扫描，但曲目保留）。
void setRootEnabled(Database& db, std::string_view rootId, bool enabled);

// design.md §20.5：把库里记着的绝对路径从 `from` 之下搬到 `to` 之下。iOS 的 App
// 容器每次重装都换目录名（/var/mobile/Containers/Data/Application/<UUID>），库里的
// 路径还指着旧容器的话，重启后整个音乐库都是「文件不在了」。库里存绝对路径的只有
// 两处：本地根的 roots.path、下载记录的 downloads.file_path（tracks.path 相对根、
// track_cache.file 相对数据目录，都不用动）。远程根不碰。
//   - 只搬「整个路径段」落在 from 之下的：/a/bc 不算在 /a/b 之下；
//   - roots.path 是 UNIQUE：搬过去撞上已有的另一行（重装后、这个办法上线之前用户又
//     导入过同一个文件夹），留下已有的那一行，旧的连它的曲目一起删掉——已有那一行
//     自己扫描出来的曲目才是对的。
// 不开事务：由调用方包（FFI handler 的惯例）。from / to 为空或相同时什么都不做。
struct RebaseCounts {
  int64_t roots = 0;      // 处理过的本地根数（含撞上而被删掉的那个）
  int64_t downloads = 0;  // 改过路径的下载记录数
};
RebaseCounts rebasePaths(Database& db, std::string_view from, std::string_view to, int64_t now);

std::optional<RootRecord> getRootById(Database& db, std::string_view id);
std::optional<RootRecord> getRootByPath(Database& db, std::string_view path);

// 按 added_at 升序（先添加的在前）列出全部根，并带上各自的存活曲目数。
std::vector<RootRecord> listRoots(Database& db);

// 远程根进 change_log 的 payload（§19.10.7）：{kind, path, locator, displayName,
// priority, accountHint:{kind, identity}}。accountHint 只是「哪个账号」的线索，
// accounts.config（密码 / 令牌）绝不带；根没绑账号时为 null。两份 payload 相等
// 即视为定义没变（nlohmann 的 Json 有 operator==，handler 据此决定要不要写行）。
Json rootSyncPayload(Database& db, const RootRecord& root);

} // namespace yinxia::db
