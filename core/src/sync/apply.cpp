#include "sync/apply.h"

#include <algorithm>
#include <chrono>
#include <stdexcept>

#include "db/repo_changelog.h"
#include "db/repo_favorites.h"
#include "db/repo_history.h"
#include "db/repo_meta.h"
#include "db/repo_playlists.h"
#include "db/track_identity.h"
#include "sync/clock.h"

namespace yinxia::sync {

using db::Database;
namespace {

int64_t systemNowMs() {
  return std::chrono::duration_cast<std::chrono::milliseconds>(
             std::chrono::system_clock::now().time_since_epoch())
      .count();
}

// ---- payload 取值（缺键 / 类型不对都当没有，由各 applyXxx 决定是不是错误）----

const Json* payloadOf(const Change& c) {
  if (!c.payload || !c.payload->is_object()) return nullptr;
  return &*c.payload;
}

std::optional<std::string> payloadString(const Change& c, const char* key) {
  const Json* p = payloadOf(c);
  if (!p) return std::nullopt;
  auto it = p->find(key);
  if (it == p->end() || !it->is_string()) return std::nullopt;
  return it->get<std::string>();
}

std::optional<int64_t> payloadInt(const Change& c, const char* key) {
  const Json* p = payloadOf(c);
  if (!p) return std::nullopt;
  auto it = p->find(key);
  if (it == p->end() || !it->is_number_integer()) return std::nullopt;
  return it->get<int64_t>();
}

const Json* trackHint(const Change& c) {
  const Json* p = payloadOf(c);
  if (!p) return nullptr;
  auto it = p->find("track");
  if (it == p->end() || !it->is_object()) return nullptr;
  return &*it;
}

void bindOpt(db::Statement& st, int col, const std::optional<std::string>& v) {
  if (v) st.bindText(col, *v); else st.bindNull(col);
}

// 行上已有的 rev 和远端的 rev 取大再 +1：rev 的约定是「本机单调递增」，
// 直接抄远端的会让下一次本机写入的 rev 比上一次小。
int64_t mergedRev(const std::optional<int64_t>& localRev, int64_t remoteRev) {
  return localRev ? std::max(*localRev, remoteRev) + 1 : remoteRev;
}

// ---- 挂起队列 ----

// 同一实体只留最新一条未解析变更（LWW 合并）：后到的 seq 不一定更「新」——
// 离线设备晚推的变更 seq 大、updated_at 小。
void upsertPending(Database& db, const Change& c, int64_t now) {
  {
    auto find = db.prepare("SELECT updated_at, device_id FROM sync_pending WHERE entity = ? AND entity_id = ?");
    find.bindText(1, c.entity);
    find.bindText(2, c.entityId);
    if (find.step()) {
      if (compareVersions(c.updatedAt, c.deviceId, find.columnInt64(0), find.columnText(1)) !=
          Verdict::kRemoteWins) {
        return;
      }
      auto upd = db.prepare(
          "UPDATE sync_pending SET updated_at = ?, device_id = ?, payload = ?, created_at = ? "
          "WHERE entity = ? AND entity_id = ?");
      upd.bindInt64(1, c.updatedAt);
      upd.bindText(2, c.deviceId);
      upd.bindText(3, changeToJson(c).dump());
      upd.bindInt64(4, now);
      upd.bindText(5, c.entity);
      upd.bindText(6, c.entityId);
      upd.step();
      return;
    }
  }
  auto ins = db.prepare(
      "INSERT INTO sync_pending (entity, entity_id, updated_at, device_id, payload, created_at) "
      "VALUES (?, ?, ?, ?, ?, ?)");
  ins.bindText(1, c.entity);
  ins.bindText(2, c.entityId);
  ins.bindInt64(3, c.updatedAt);
  ins.bindText(4, c.deviceId);
  ins.bindText(5, changeToJson(c).dump());
  ins.bindInt64(6, now);
  ins.step();
}

void clearPending(Database& db, const Change& c) {
  auto del = db.prepare("DELETE FROM sync_pending WHERE entity = ? AND entity_id = ?");
  del.bindText(1, c.entity);
  del.bindText(2, c.entityId);
  del.step();
}

// ---- 服务器模式：幂等 + 回声 ----

bool alreadyLogged(Database& db, const Change& c) {
  auto st = db.prepare(
      "SELECT 1 FROM change_log WHERE entity = ? AND entity_id = ? AND device_id = ? AND rev = ? LIMIT 1");
  st.bindText(1, c.entity);
  st.bindText(2, c.entityId);
  st.bindText(3, c.deviceId);
  st.bindInt64(4, c.rev);
  return st.step();
}

void echo(Database& db, const Change& c) {
  db::append(db, c.entity, c.entityId,
             c.op == "upsert"    ? db::ChangeOp::kUpsert
             : c.op == kOpDetach ? db::ChangeOp::kDetach
                                 : db::ChangeOp::kDelete,
             c.rev, c.updatedAt, c.deviceId, c.payload);
}

// 投递箱的作者游标（§19.10.6）：只往前走。
void advancePeer(Database& db, const ApplyOptions::PeerCursor& peer) {
  auto st = db.prepare(
      "INSERT INTO sync_peers (device_id, last_seq) VALUES (?, ?) "
      "ON CONFLICT(device_id) DO UPDATE SET last_seq = MAX(last_seq, excluded.last_seq)");
  st.bindText(1, peer.deviceId);
  st.bindInt64(2, peer.seq);
  st.step();
}

// ---- favorites ----

ApplyStatus applyFavorite(Database& db, const Change& c, bool serverMode, std::string& error) {
  const Json* hint = trackHint(c);
  std::optional<std::string> localId;
  if (hint) localId = db::resolveTrack(db, *hint);
  if (!localId) {
    // 没有 hint 的收藏变更永远解析不出来（迁移 003 补不上的旧行、行已级联删掉
    // 的 delete）：进挂起队列只会积灰，直接报失败让人看见。
    if (!hint) {
      error = "favorite change without track hint";
      return ApplyStatus::kFailed;
    }
    upsertPending(db, c, systemNowMs());
    // 服务器自己没有这首曲目也要转发——别的客户端可能有。
    return serverMode ? ApplyStatus::kApplied : ApplyStatus::kUnresolved;
  }
  auto existing = db::getFavorite(db, *localId);
  if (existing) {
    switch (compareVersions(c.updatedAt, c.deviceId, existing->updatedAt, existing->deviceId)) {
      case Verdict::kSame: return ApplyStatus::kDuplicate;
      case Verdict::kLocalWins: return ApplyStatus::kStale;
      case Verdict::kRemoteWins: break;
    }
  }
  const auto trackRef = payloadString(c, "trackRef");
  const int64_t addedAt = payloadInt(c, "addedAt").value_or(c.updatedAt);
  if (c.op == "upsert") {
    if (existing) {
      auto upd = db.prepare(
          "UPDATE favorites SET track_ref = ?, added_at = ?, rev = ?, updated_at = ?, device_id = ?, "
          "deleted_at = NULL WHERE track_id = ?");
      bindOpt(upd, 1, trackRef);
      upd.bindInt64(2, addedAt);
      upd.bindInt64(3, mergedRev(existing->rev, c.rev));
      upd.bindInt64(4, c.updatedAt);
      upd.bindText(5, c.deviceId);
      upd.bindText(6, *localId);
      upd.step();
    } else {
      auto ins = db.prepare(
          "INSERT INTO favorites (track_id, track_ref, added_at, rev, updated_at, device_id, deleted_at) "
          "VALUES (?, ?, ?, ?, ?, ?, NULL)");
      ins.bindText(1, *localId);
      bindOpt(ins, 2, trackRef);
      ins.bindInt64(3, addedAt);
      ins.bindInt64(4, c.rev);
      ins.bindInt64(5, c.updatedAt);
      ins.bindText(6, c.deviceId);
      ins.step();
    }
  } else {
    if (existing) {
      auto upd = db.prepare(
          "UPDATE favorites SET track_ref = ?, rev = ?, updated_at = ?, device_id = ?, deleted_at = ? "
          "WHERE track_id = ?");
      bindOpt(upd, 1, trackRef);
      upd.bindInt64(2, mergedRev(existing->rev, c.rev));
      upd.bindInt64(3, c.updatedAt);
      upd.bindText(4, c.deviceId);
      upd.bindInt64(5, c.updatedAt);
      upd.bindText(6, *localId);
      upd.step();
    } else {
      // 没有行也落一条墓碑：挡住第三台设备离线期间记下的、更早的收藏 upsert。
      auto ins = db.prepare(
          "INSERT INTO favorites (track_id, track_ref, added_at, rev, updated_at, device_id, deleted_at) "
          "VALUES (?, ?, ?, ?, ?, ?, ?)");
      ins.bindText(1, *localId);
      bindOpt(ins, 2, trackRef);
      ins.bindInt64(3, addedAt);
      ins.bindInt64(4, c.rev);
      ins.bindInt64(5, c.updatedAt);
      ins.bindText(6, c.deviceId);
      ins.bindInt64(7, c.updatedAt);
      ins.step();
    }
  }
  clearPending(db, c);
  return ApplyStatus::kApplied;
}

// ---- playlists ----

ApplyStatus applyPlaylist(Database& db, const Change& c, std::string& error) {
  auto existing = db::getPlaylistById(db, c.entityId);

  // §19.11 detach：对端把这个歌单改成了仅本机。本机有这一行就照做，没有就没什么
  // 可做。不走 LWW——detach 的意思是「从现在起别再合并」，它永远赢。
  if (c.op == kOpDetach) {
    if (!existing || existing->localOnly) return ApplyStatus::kDuplicate;
    auto upd = db.prepare(
        "UPDATE playlists SET local_only = 1, rev = ?, updated_at = ?, device_id = ? WHERE id = ?");
    upd.bindInt64(1, mergedRev(existing->rev, c.rev));
    upd.bindInt64(2, c.updatedAt);
    upd.bindText(3, c.deviceId);
    upd.bindText(4, c.entityId);
    upd.step();
    return ApplyStatus::kApplied;
  }
  // 仅本机歌单：别的设备发来的任何改名 / 排序 / 删除都不理会（它那边早已解除同步）。
  if (existing && existing->localOnly) return ApplyStatus::kStale;
  if (existing) {
    switch (compareVersions(c.updatedAt, c.deviceId, existing->updatedAt, existing->deviceId)) {
      case Verdict::kSame: return ApplyStatus::kDuplicate;
      case Verdict::kLocalWins: return ApplyStatus::kStale;
      case Verdict::kRemoteWins: break;
    }
  }
  const auto name = payloadString(c, "name");
  const auto sortKey = payloadString(c, "sortKey");
  if (c.op == "upsert") {
    if (!name || !sortKey) {
      error = "playlist upsert without name/sortKey payload";
      return ApplyStatus::kFailed;
    }
    const int64_t createdAt = payloadInt(c, "createdAt").value_or(c.updatedAt);
    if (existing) {
      auto upd = db.prepare(
          "UPDATE playlists SET name = ?, sort_key = ?, rev = ?, updated_at = ?, device_id = ?, "
          "deleted_at = NULL WHERE id = ?");
      upd.bindText(1, *name);
      upd.bindText(2, *sortKey);
      upd.bindInt64(3, mergedRev(existing->rev, c.rev));
      upd.bindInt64(4, c.updatedAt);
      upd.bindText(5, c.deviceId);
      upd.bindText(6, c.entityId);
      upd.step();
    } else {
      auto ins = db.prepare(
          "INSERT INTO playlists (id, name, sort_key, created_at, rev, updated_at, device_id, deleted_at) "
          "VALUES (?, ?, ?, ?, ?, ?, ?, NULL)");
      ins.bindText(1, c.entityId);
      ins.bindText(2, *name);
      ins.bindText(3, *sortKey);
      ins.bindInt64(4, createdAt);
      ins.bindInt64(5, c.rev);
      ins.bindInt64(6, c.updatedAt);
      ins.bindText(7, c.deviceId);
      ins.step();
    }
    return ApplyStatus::kApplied;
  }
  // delete
  if (existing) {
    auto upd = db.prepare(
        "UPDATE playlists SET rev = ?, updated_at = ?, device_id = ?, deleted_at = ? WHERE id = ?");
    upd.bindInt64(1, mergedRev(existing->rev, c.rev));
    upd.bindInt64(2, c.updatedAt);
    upd.bindText(3, c.deviceId);
    upd.bindInt64(4, c.updatedAt);
    upd.bindText(5, c.entityId);
    upd.step();
    return ApplyStatus::kApplied;
  }
  // 本机没有这个歌单：有快照就落一条墓碑（挡住离线设备更早的改名 / 排序），
  // 没快照插不了行，也没什么可删。
  if (!name || !sortKey) return ApplyStatus::kApplied;
  auto ins = db.prepare(
      "INSERT INTO playlists (id, name, sort_key, created_at, rev, updated_at, device_id, deleted_at) "
      "VALUES (?, ?, ?, ?, ?, ?, ?, ?)");
  ins.bindText(1, c.entityId);
  ins.bindText(2, *name);
  ins.bindText(3, *sortKey);
  ins.bindInt64(4, payloadInt(c, "createdAt").value_or(c.updatedAt));
  ins.bindInt64(5, c.rev);
  ins.bindInt64(6, c.updatedAt);
  ins.bindText(7, c.deviceId);
  ins.bindInt64(8, c.updatedAt);
  ins.step();
  return ApplyStatus::kApplied;
}

// ---- playlist_items ----

// 列序和 repo_playlists.cpp 的 kItemColumns 一致；那边没有按 id 取单行的
// 函数，这里自己读（rev 要参与 mergedRev）。
std::optional<db::PlaylistItemRecord> findItem(Database& db, std::string_view id) {
  auto st = db.prepare(
      "SELECT id, playlist_id, track_id, track_ref, sort_key, added_at, rev, updated_at, device_id, "
      "deleted_at FROM playlist_items WHERE id = ?");
  st.bindText(1, id);
  if (!st.step()) return std::nullopt;
  db::PlaylistItemRecord r;
  r.id = st.columnText(0);
  r.playlistId = st.columnText(1);
  if (!st.columnIsNull(2)) r.trackId = st.columnText(2);
  if (!st.columnIsNull(3)) r.trackRef = st.columnText(3);
  r.sortKey = st.columnText(4);
  r.addedAt = st.columnInt64(5);
  r.rev = st.columnInt64(6);
  r.updatedAt = st.columnInt64(7);
  r.deviceId = st.columnText(8);
  if (!st.columnIsNull(9)) r.deletedAt = st.columnInt64(9);
  return r;
}

ApplyStatus applyPlaylistItem(Database& db,
                              const Change& c,
                              bool serverMode,
                              std::string& error) {
  auto existing = findItem(db, c.entityId);
  // 仅本机歌单下的条目：入站变更一概不理（§19.11）。看条目现在所属的歌单，
  // 或者（本机还没有这条）payload 指向的歌单。
  {
    auto playlistId = existing ? std::optional<std::string>(existing->playlistId)
                               : payloadString(c, "playlistId");
    if (playlistId) {
      auto playlist = db::getPlaylistById(db, *playlistId);
      if (playlist && playlist->localOnly) return ApplyStatus::kStale;
    }
  }
  std::optional<std::string> localTrack;
  if (const Json* hint = trackHint(c)) localTrack = db::resolveTrack(db, *hint);
  if (existing) {
    switch (compareVersions(c.updatedAt, c.deviceId, existing->updatedAt, existing->deviceId)) {
      case Verdict::kSame:
        // 同一条变更，但本机这行当初是以占位落下的（曲目还没到）——现在能解析
        // 了就只补 track_id，这是 retryPending 走进来的路。
        if (c.op == "upsert" && !existing->trackId && localTrack) {
          auto upd = db.prepare("UPDATE playlist_items SET track_id = ? WHERE id = ?");
          upd.bindText(1, *localTrack);
          upd.bindText(2, c.entityId);
          upd.step();
          clearPending(db, c);
          return ApplyStatus::kApplied;
        }
        return ApplyStatus::kDuplicate;
      case Verdict::kLocalWins: return ApplyStatus::kStale;
      case Verdict::kRemoteWins: break;
    }
  }
  if (c.op == "delete") {
    // 条目在本机不存在就没什么可删。不落墓碑：歌单项的 id 每次添加都是新的，
    // 离线设备的旧 upsert 不可能复活同一个 id。
    if (existing) {
      auto upd = db.prepare(
          "UPDATE playlist_items SET rev = ?, updated_at = ?, device_id = ?, deleted_at = ? WHERE id = ?");
      upd.bindInt64(1, mergedRev(existing->rev, c.rev));
      upd.bindInt64(2, c.updatedAt);
      upd.bindText(3, c.deviceId);
      upd.bindInt64(4, c.updatedAt);
      upd.bindText(5, c.entityId);
      upd.step();
    }
    clearPending(db, c);
    return ApplyStatus::kApplied;
  }

  auto playlistId = payloadString(c, "playlistId");
  auto sortKey = payloadString(c, "sortKey");
  if (!playlistId || !sortKey) {
    error = "playlist item upsert without playlistId/sortKey payload";
    return ApplyStatus::kFailed;
  }
  // 外键：歌单行得先到。按 seq 顺序应用时它的 create 一定在前面；到了这里还没
  // 有，多半是服务器的 change_log 被裁剪过（v1 不裁）——记失败，不静默丢。
  if (!db::getPlaylistById(db, *playlistId)) {
    error = "playlist not found: " + *playlistId;
    return ApplyStatus::kFailed;
  }
  const auto trackRef = payloadString(c, "trackRef");
  if (existing) {
    // track_id / track_ref 只在远端给得出值时才覆盖：解析不出来时保留本机原来
    // 指向的曲目，别把一条好好的条目改成占位。
    auto upd = db.prepare(
        "UPDATE playlist_items SET playlist_id = ?, track_id = COALESCE(?, track_id), "
        "track_ref = COALESCE(?, track_ref), sort_key = ?, rev = ?, updated_at = ?, device_id = ?, "
        "deleted_at = NULL WHERE id = ?");
    upd.bindText(1, *playlistId);
    if (localTrack) upd.bindText(2, *localTrack); else upd.bindNull(2);
    bindOpt(upd, 3, trackRef);
    upd.bindText(4, *sortKey);
    upd.bindInt64(5, mergedRev(existing->rev, c.rev));
    upd.bindInt64(6, c.updatedAt);
    upd.bindText(7, c.deviceId);
    upd.bindText(8, c.entityId);
    upd.step();
  } else {
    auto ins = db.prepare(
        "INSERT INTO playlist_items (id, playlist_id, track_id, track_ref, sort_key, added_at, rev, "
        "updated_at, device_id, deleted_at) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, NULL)");
    ins.bindText(1, c.entityId);
    ins.bindText(2, *playlistId);
    if (localTrack) ins.bindText(3, *localTrack); else ins.bindNull(3);
    bindOpt(ins, 4, trackRef);
    ins.bindText(5, *sortKey);
    ins.bindInt64(6, payloadInt(c, "addedAt").value_or(c.updatedAt));
    ins.bindInt64(7, c.rev);
    ins.bindInt64(8, c.updatedAt);
    ins.bindText(9, c.deviceId);
    ins.step();
  }
  // 解析不出来：条目先以「不可用」落库（保留位置）；有 hint 才挂起重试——
  // 没有 hint 的（曲目在来源设备上就被删了）重试多少次也一样。
  if (localTrack) clearPending(db, c);
  else if (trackHint(c)) upsertPending(db, c, systemNowMs());
  if (localTrack || serverMode) return ApplyStatus::kApplied;
  return ApplyStatus::kUnresolved;
}

// ---- history / playstate（change.h 里两条常量的注释）----

// 历史是追加：按 (device_id, played_at, 曲目身份) 去重后插一行。曲目解析不出来
// 也能落——play_history.track_ref 存引用串，「最近播放」会把它当不可用条目。
ApplyStatus applyHistory(Database& db, const Change& c, std::string& error) {
  const int64_t playedAt = payloadInt(c, "playedAt").value_or(c.updatedAt);
  std::optional<std::string> trackId;
  std::optional<std::string> trackRef = payloadString(c, "trackRef");
  if (const Json* hint = trackHint(c)) {
    trackId = db::resolveTrack(db, *hint);
    if (!trackRef && trackId) trackRef = db::trackRefOf(db, *trackId);
  }
  {
    // 同一设备、同一时刻、同一首（解析出 track_id 的按 id，没解析出的按引用串）
    // 已经有了就是重复——重推 / 重导都靠这个。
    bool exists;
    if (trackId) {
      auto find = db.prepare(
          "SELECT 1 FROM play_history WHERE device_id = ? AND played_at = ? AND track_id = ? LIMIT 1");
      find.bindText(1, c.deviceId);
      find.bindInt64(2, playedAt);
      find.bindText(3, *trackId);
      exists = find.step();
    } else {
      auto find = db.prepare(
          "SELECT 1 FROM play_history WHERE device_id = ? AND played_at = ? AND track_id IS NULL "
          "AND track_ref IS ? LIMIT 1");
      find.bindText(1, c.deviceId);
      find.bindInt64(2, playedAt);
      if (trackRef) find.bindText(3, *trackRef); else find.bindNull(3);
      exists = find.step();
    }
    if (exists) return ApplyStatus::kDuplicate;
  }
  if (!trackId && !trackRef) {
    error = "history entry has no track reference";
    return ApplyStatus::kFailed;
  }
  db::appendHistory(db, trackId, trackRef, playedAt, payloadInt(c, "positionMs").value_or(0),
                    c.deviceId);
  return ApplyStatus::kApplied;
}

// 进度：解析出曲目后按 updated_at LWW；解析不出来进挂起队列（play_state 要 track_id）。
ApplyStatus applyPlayState(Database& db, const Change& c, bool serverMode, std::string& error) {
  const Json* hint = trackHint(c);
  std::optional<std::string> trackId;
  if (hint) trackId = db::resolveTrack(db, *hint);
  if (!trackId) {
    if (!hint) {
      error = "playstate change without track hint";
      return ApplyStatus::kFailed;
    }
    upsertPending(db, c, systemNowMs());
    return serverMode ? ApplyStatus::kApplied : ApplyStatus::kUnresolved;
  }
  if (auto existing = db::getPlayState(db, *trackId)) {
    switch (compareVersions(c.updatedAt, c.deviceId, existing->updatedAt, existing->deviceId)) {
      case Verdict::kSame: return ApplyStatus::kDuplicate;
      case Verdict::kLocalWins: return ApplyStatus::kStale;
      case Verdict::kRemoteWins: break;
    }
  }
  db::savePlayState(db, *trackId, payloadInt(c, "positionMs").value_or(0), c.updatedAt, c.deviceId);
  clearPending(db, c);
  return ApplyStatus::kApplied;
}

ApplyStatus applyOne(Database& db, const Change& c, const ApplyOptions& opts, std::string& error) {
  ApplyStatus st;
  if (c.entity == kEntityFavorites) {
    st = applyFavorite(db, c, opts.serverMode, error);
  } else if (c.entity == kEntityPlaylists) {
    st = applyPlaylist(db, c, error);
  } else if (c.entity == kEntityPlaylistItems) {
    st = applyPlaylistItem(db, c, opts.serverMode, error);
  } else if (c.entity == kEntityHistory) {
    st = applyHistory(db, c, error);
  } else if (c.entity == kEntityPlayState) {
    st = applyPlayState(db, c, opts.serverMode, error);
  } else {
    error = "unsupported entity: " + c.entity;
    return ApplyStatus::kFailed;
  }
  if (st == ApplyStatus::kApplied && opts.echoToLog) echo(db, c);
  return st;
}

int64_t getCursor(Database& db, std::string_view key) {
  auto v = db::getMeta(db, key);
  if (!v) return 0;
  try {
    return std::stoll(*v);
  } catch (const std::exception&) {
    return 0;
  }
}

void setCursor(Database& db, std::string_view key, int64_t seq) {
  db::setMeta(db, key, std::to_string(seq));
}

} // namespace

const char* toString(ApplyStatus s) {
  switch (s) {
    case ApplyStatus::kApplied: return "applied";
    case ApplyStatus::kStale: return "stale";
    case ApplyStatus::kDuplicate: return "duplicate";
    case ApplyStatus::kUnresolved: return "unresolved";
    case ApplyStatus::kFailed: return "failed";
  }
  return "failed";
}

ApplyReport applyChanges(Database& db,
                         const std::vector<Change>& changes,
                         const ApplyOptions& opts) {
  ApplyReport report;
  report.outcomes.reserve(changes.size());
  auto txn = db.begin();
  for (size_t i = 0; i < changes.size(); ++i) {
    const auto& c = changes[i];
    // 对端的时间戳先进逻辑时钟（§19.10.9）：本机接下来写的东西要排在它后面，
    // 哪怕本机系统时间比它慢。
    observe(db, c.updatedAt);
    ApplyOutcome o;
    o.index = i;
    o.entityId = c.entityId;
    try {
      if (opts.echoToLog && alreadyLogged(db, c)) {
        o.status = ApplyStatus::kDuplicate;
      } else {
        o.status = applyOne(db, c, opts, o.error);
      }
    } catch (const std::exception& e) {
      o.status = ApplyStatus::kFailed;
      o.error = e.what();
    }
    switch (o.status) {
      case ApplyStatus::kApplied: ++report.applied; break;
      case ApplyStatus::kStale: ++report.stale; break;
      case ApplyStatus::kDuplicate: ++report.duplicate; break;
      case ApplyStatus::kUnresolved: ++report.unresolved; break;
      case ApplyStatus::kFailed: ++report.failed; break;
    }
    report.outcomes.push_back(std::move(o));
  }
  if (opts.requireComplete && report.failed != 0) return report;
  if (opts.pullCursor) setCursor(db, kMetaPullCursor, *opts.pullCursor);
  if (opts.peerCursor) advancePeer(db, *opts.peerCursor);
  txn.commit();
  return report;
}

int64_t retryPending(Database& db) {
  struct Pending {
    std::string entity;
    std::string entityId;
    Change change;
  };
  std::vector<Pending> rows;
  {
    auto st = db.prepare("SELECT entity, entity_id, payload FROM sync_pending");
    while (st.step()) {
      Pending p;
      p.entity = st.columnText(0);
      p.entityId = st.columnText(1);
      try {
        p.change = changeFromJson(Json::parse(st.columnText(2)));
      } catch (const std::exception&) {
        continue; // 坏行留着不动；它不会被清掉也不会被应用，下次 reset 才走
      }
      rows.push_back(std::move(p));
    }
  }
  int64_t resolved = 0;
  auto txn = db.begin();
  for (const auto& p : rows) {
    const Json* hint = trackHint(p.change);
    if (!hint || !db::resolveTrack(db, *hint)) continue;
    std::string error;
    try {
      const auto status = applyOne(db, p.change, ApplyOptions{}, error);
      if (status == ApplyStatus::kFailed || status == ApplyStatus::kUnresolved) continue;
    } catch (const std::exception&) {
      continue;
    }
    clearPending(db, p.change);
    ++resolved;
  }
  txn.commit();
  return resolved;
}

int64_t pendingCount(Database& db) {
  auto st = db.prepare("SELECT COUNT(*) FROM sync_pending");
  st.step();
  return st.columnInt64(0);
}

int64_t getPullCursor(Database& db) { return getCursor(db, kMetaPullCursor); }
int64_t getPushCursor(Database& db) { return getCursor(db, kMetaPushCursor); }
void setPullCursor(Database& db, int64_t seq) { setCursor(db, kMetaPullCursor, seq); }
void setPushCursor(Database& db, int64_t seq) { setCursor(db, kMetaPushCursor, seq); }

void resetSyncState(Database& db) {
  auto txn = db.begin();
  db.prepare("DELETE FROM sync_pending").step();
  setCursor(db, kMetaPullCursor, 0);
  setCursor(db, kMetaPushCursor, 0);
  txn.commit();
}

} // namespace yinxia::sync
