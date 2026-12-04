#pragma once
#include <cstdint>
#include <string_view>

#include "db/connection.h"
#include "util/json.h"

namespace yinxia::backup {

using db::Database;

// design.md §6.9（FR-6.5）：把用户资料导出成一个 JSON、再合并回另一个库。
//
// 备份的是**用户资料**而不是库：收藏、歌单（含条目）、播放历史、播放进度。
// 曲目本身（tracks 表）不备——那是文件的镜像，换台机器扫一遍就有；资料里的
// 曲目用跨设备身份引用（`trackRef` + `track` hint，db/track_identity.h），导入时
// 在本机库里找回自己的行，找不到的进同步的挂起队列（sync_pending），扫到后
// 自动补上。所以备份和同步共用一套身份与合并规则：导入收藏 / 歌单就是把这些
// 条目当成一批远端变更（updated_at / device_id 用备份里记的）走 sync::applyChanges
// 的 LWW，回声进本机 change_log——导入的东西会继续同步到别的设备。
//
// 例外是仅本机歌单（design.md §19.11）：它和它的条目不进 change_log，也不能走
// apply（apply 对仅本机歌单下的条目一律判 stale）。本机没有同 id 歌单时原样建一个
// 仅本机的（连同条目）；已有同 id 歌单的不动。
//
// 历史和进度不走 change_log（repo_history.h 头注）：历史按 (trackRef, playedAt,
// deviceId) 去重后追加，进度按 updated_at LWW。

struct ImportReport {
  // 备份文件里各有多少条。
  int64_t favorites = 0;
  int64_t playlists = 0;
  int64_t items = 0;
  int64_t history = 0;
  int64_t playStates = 0;
  // 走 sync::applyChanges 的那三类的结局（和 SyncApplyReport 同义）。
  int64_t applied = 0;
  int64_t stale = 0;
  int64_t duplicate = 0;
  int64_t unresolved = 0;
  int64_t failed = 0;
  int64_t historyAdded = 0;
  int64_t playStatesApplied = 0;
  std::string firstError;
};

// 当前状态快照。只收活的（没打墓碑的）行。
Json exportBackup(Database& db);

// 把 [backup]（exportBackup 的产物）合进 [db]。不删任何现有数据。
// 格式不对抛 std::runtime_error("invalid_arg: ...")。事务：收藏 / 歌单那批走
// sync::applyChanges（它自己开一个），历史 / 进度再一个；两段之间崩了顶多
// 导入一半，重跑一遍是幂等的（LWW + 去重）。
ImportReport importBackup(Database& db,
                          const Json& backup,
                          std::string_view deviceId,
                          int64_t now);

} // namespace yinxia::backup
