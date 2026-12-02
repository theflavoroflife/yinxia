#pragma once
#include <cstdint>
#include <optional>
#include <string>
#include <string_view>
#include <vector>

#include "db/connection.h"

namespace yinxia::db {

// design.md §5.2 downloads 表。和 play_history / play_state 一样**不写
// change_log**：下载任务是本机的运行状态（进度、暂停、失败原因），跨设备同步
// 没有意义——另一台设备既没有这个文件、也接不上这次 HTTP 连接。真正该同步的
// 是下载完成后落到 tracks 里的那一行，那条路径由 repo_tracks 负责。

enum class DownloadState { kQueued, kRunning, kPaused, kDone, kFailed, kCancelled };

// 与 schema 注释里的字面量一一对应：queued|running|paused|done|failed|cancelled。
// 两个方向都公开，是因为 ffi/ 要把 JSON 里的字符串转成枚举、再把枚举转回去。
std::string_view toString(DownloadState state);

// downloads.kind 的两个取值（迁移 004）。
inline constexpr std::string_view kDownloadKindSource = "source";
inline constexpr std::string_view kDownloadKindL2 = "l2";
// 无法识别的字符串抛 std::invalid_argument（库里存了未知状态说明数据被外部
// 改坏或 schema 走在了代码前面，静默降级成 kQueued 会让错误更难查）。
DownloadState parseDownloadState(std::string_view text);

struct DownloadRecord {
  std::string id;
  std::string sourceId;
  std::string remoteId;
  std::string title;
  std::string artist;
  std::string album;
  std::string url;
  std::string format;
  std::optional<std::string> quality;
  std::optional<int64_t> bytesTotal;   // 服务器没给 Content-Length 时为空
  int64_t bytesDone = 0;
  DownloadState state = DownloadState::kQueued;
  std::optional<std::string> errorCode;
  std::optional<std::string> license;
  std::optional<std::string> pageUrl;
  std::optional<std::string> coverUrl;
  std::optional<std::string> filePath; // 下载完成后才有
  int64_t createdAt = 0;
  int64_t updatedAt = 0;
  // 迁移 004：'source'（在线曲源）| 'l2'（从同步服务器拉的文件，§6.7 L2）。
  std::string kind = std::string(kDownloadKindSource);
  // 随每次 HTTP 请求带的额外头，JSON 对象文本（`{"Authorization": "Bearer …"}`）。
  // L2 的鉴权靠它；在线曲源不用。
  std::optional<std::string> headers;
};

// enqueue 的入参。不含 id/state/bytes_done/时间戳——这些由 repo_downloads 决定。
struct DownloadRequest {
  std::string sourceId;
  std::string remoteId;
  std::string title;
  std::string artist;
  std::string album;
  std::string url;
  std::string format;
  std::optional<std::string> quality;
  std::optional<int64_t> bytesTotal;
  std::optional<std::string> license;
  std::optional<std::string> pageUrl;
  std::optional<std::string> coverUrl;
  std::string kind = std::string(kDownloadKindSource);
  std::optional<std::string> headers;
};

// 入队一个下载任务，返回任务 id。(source_id, remote_id) 上有 UNIQUE 约束，
// 所以重复入队同一首歌时：
//   - 已存在且 state == kDone：原样返回旧 id，不动任何字段（已经下好了，
//     重新排队只会白白再下一遍并覆盖本地文件）；
//   - 已存在且是其它状态（queued/running/paused/failed/cancelled）：复用旧行，
//     重置成 kQueued、bytes_done=0、清空 error_code，并用新的 url/元数据覆盖
//     （url 可能是带时效签名的，旧的多半已经失效），updated_at=now；
//   - 不存在：插入新行，state=kQueued，created_at=updated_at=now。
std::string enqueue(Database& db, const DownloadRequest& request, int64_t now);

// 更新下载进度。bytesTotal 为空表示"保持原值不变"（而不是把它清成 NULL）——
// 首次拿到 Content-Length 时传入，之后每次进度回调只传 bytesDone。
// id 不存在时抛 std::runtime_error。
void updateProgress(Database& db,
                     std::string_view id,
                     int64_t bytesDone,
                     std::optional<int64_t> bytesTotal,
                     int64_t now);

// 切换任务状态。errorCode 只在 kFailed 时有意义；传入 std::nullopt 会把
// error_code 清空（从 failed 重新排队时就该这样），所以它不是"保持不变"语义，
// 和 updateProgress 的 bytesTotal 不同——这里每次状态变化都应该明确表态。
void setState(Database& db,
               std::string_view id,
               DownloadState state,
               std::optional<std::string_view> errorCode,
               int64_t now);

// 实际文件落盘后登记路径，丢弃文件时传 nullopt 清除。移动/校验在 download/。
void setFilePath(Database& db, std::string_view id, std::optional<std::string_view> filePath,
                 int64_t now);
// 队列领取按全局入队顺序，只取 worker 本次可能用到的候选任务。
std::vector<DownloadRecord> listOldestQueued(Database& db, int64_t limit);

// 按任务 id 查。名字带 Download 前缀是因为 repo_tracks.h 里已经有一个
// 同参数、只是返回类型不同的 getById——同一 namespace 下这构不成合法重载，
// 两个头文件一旦被同一个 TU 同时 include 就会编译失败。
std::optional<DownloadRecord> getDownloadById(Database& db, std::string_view id);

// 按 (source_id, remote_id) 查——给 UI 判断"这首歌是不是已经在下载队列里了"。
std::optional<DownloadRecord> findByRemote(Database& db,
                                            std::string_view sourceId,
                                            std::string_view remoteId);

// 按 created_at 倒序（最近入队在前）分页列出；state 为空表示不过滤。
// created_at 相同时用 id 升序兜底，保证顺序稳定、可测。
std::vector<DownloadRecord> listDownloads(Database& db,
                                           std::optional<DownloadState> state,
                                           int64_t offset,
                                           int64_t limit);

// 物理删除任务记录（downloads 没有 deleted_at，也不需要墓碑）。不删已下好的
// 文件——"清掉任务记录"和"删掉歌"是两件事，后者由上层决定。
// id 不存在时是 no-op，不抛异常：删一个已经不在了的任务，结果和预期一致。
void removeDownload(Database& db, std::string_view id);

// 按 (artist, album) 精确匹配整组任务，供 download.removeAlbum（§7.2 下载页
// 的「按专辑删除」）。匹配的是**原始字符串**：空串就是「未知艺术家/未知专辑」
// 那一组（落盘时的兜底值只进路径，不回写这一列），UI 分组用的也是同一份原始
// 值，两边看到的是同一个分组。排序同 listDownloads（created_at 倒序 + id 兜底），
// 顺序在这里不重要，稳定是为了可测。
std::vector<DownloadRecord> listDownloadsByAlbum(Database& db,
                                                  std::string_view artist,
                                                  std::string_view album);

} // namespace yinxia::db
