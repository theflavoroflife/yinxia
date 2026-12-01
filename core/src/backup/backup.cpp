#include "backup/backup.h"

#include <optional>
#include <stdexcept>
#include <string>
#include <vector>

#include "db/repo_favorites.h"
#include "db/repo_history.h"
#include "db/repo_playlists.h"
#include "db/track_identity.h"
#include "sync/apply.h"
#include "sync/change.h"

namespace yinxia::backup {

using db::Database;

namespace {

constexpr const char* kFormat = "yinxia-backup";
constexpr int64_t kVersion = 1;

std::optional<std::string> optString(const Json& j, const char* key) {
  auto it = j.find(key);
  if (it == j.end() || !it->is_string()) return std::nullopt;
  return it->get<std::string>();
}

int64_t intOr(const Json& j, const char* key, int64_t fallback) {
  auto it = j.find(key);
  if (it == j.end() || !it->is_number_integer()) return fallback;
  return it->get<int64_t>();
}

Json strJson(const std::optional<std::string>& v) { return v ? Json(*v) : Json(nullptr); }

Json hintJson(const std::optional<Json>& v) { return v ? *v : Json(nullptr); }

// 收藏 / 歌单项在备份里的引用方式：trackRef 字符串 + 拆开字段的 hint。
Json trackRefJson(Database& db, const std::optional<std::string>& trackId,
                  const std::optional<std::string>& trackRef) {
  Json j{{"trackRef", trackRef ? Json(*trackRef) : Json(nullptr)}};
  if (trackId) j["track"] = hintJson(db::trackHintOf(db, *trackId));
  return j;
}

std::string entityKey(const Json& entry, const char* fallbackPrefix) {
  if (auto ref = optString(entry, "trackRef"); ref && !ref->empty()) return *ref;
  const auto* hint = entry.count("track") ? &entry.at("track") : nullptr;
  if (hint != nullptr && hint->is_object()) {
    if (auto cid = optString(*hint, "contentId")) return "cid:" + *cid;
    return fallbackPrefix + std::string(optString(*hint, "title").value_or("?"));
  }
  return fallbackPrefix + std::to_string(entry.size());
}

} // namespace

Json exportBackup(Database& db) {
  Json favorites = Json::array();
  for (const auto& f : db::listFavorites(db)) {
    Json e = trackRefJson(db, f.trackId, f.trackRef);
    e["addedAt"] = f.addedAt;
    e["updatedAt"] = f.updatedAt;
    e["deviceId"] = f.deviceId;
    favorites.push_back(std::move(e));
  }

  Json playlists = Json::array();
  for (const auto& p : db::listPlaylists(db)) {
    playlists.push_back(Json{{"id", p.id},
                             {"name", p.name},
                             {"sortKey", p.sortKey},
                             {"createdAt", p.createdAt},
                             {"updatedAt", p.updatedAt},
                             {"deviceId", p.deviceId}});
  }

  Json items = Json::array();
  {
    auto st = db.prepare(
        "SELECT id, playlist_id, track_id, track_ref, sort_key, added_at, updated_at, device_id "
        "FROM playlist_items WHERE deleted_at IS NULL ORDER BY playlist_id, sort_key");
    while (st.step()) {
      std::optional<std::string> trackId;
      if (!st.columnIsNull(2)) trackId = st.columnText(2);
      std::optional<std::string> trackRef;
      if (!st.columnIsNull(3)) trackRef = st.columnText(3);
      Json e = trackRefJson(db, trackId, trackRef);
      e["id"] = st.columnText(0);
      e["playlistId"] = st.columnText(1);
      e["sortKey"] = st.columnText(4);
      e["addedAt"] = st.columnInt64(5);
      e["updatedAt"] = st.columnInt64(6);
      e["deviceId"] = st.columnText(7);
      items.push_back(std::move(e));
    }
  }

  Json history = Json::array();
  {
    auto st = db.prepare(
        "SELECT track_id, track_ref, played_at, position_ms, device_id FROM play_history "
        "ORDER BY played_at ASC, id ASC");
    while (st.step()) {
      std::optional<std::string> trackId;
      if (!st.columnIsNull(0)) trackId = st.columnText(0);
      std::optional<std::string> trackRef;
      if (!st.columnIsNull(1)) trackRef = st.columnText(1);
      Json e = trackRefJson(db, trackId, trackRef);
      e["playedAt"] = st.columnInt64(2);
      e["positionMs"] = st.columnInt64(3);
      e["deviceId"] = st.columnText(4);
      history.push_back(std::move(e));
    }
  }

  Json playStates = Json::array();
  {
    auto st = db.prepare(
        "SELECT track_id, position_ms, updated_at, device_id FROM play_state ORDER BY track_id");
    while (st.step()) {
      std::string trackId = st.columnText(0);
      Json e = trackRefJson(db, trackId, db::trackRefOf(db, trackId));
      e["positionMs"] = st.columnInt64(1);
      e["updatedAt"] = st.columnInt64(2);
      e["deviceId"] = st.columnText(3);
      playStates.push_back(std::move(e));
    }
  }

  return Json{{"format", kFormat},
              {"version", kVersion},
              {"favorites", std::move(favorites)},
              {"playlists", std::move(playlists)},
              {"playlistItems", std::move(items)},
              {"playHistory", std::move(history)},
              {"playState", std::move(playStates)}};
}

ImportReport importBackup(Database& db,
                          const Json& backup,
                          std::string_view deviceId,
                          int64_t now) {
  if (!backup.is_object() || backup.value("format", std::string()) != kFormat) {
    throw std::runtime_error("invalid_arg: not a yinxia backup (format mismatch)");
  }
  const auto version = intOr(backup, "version", 0);
  if (version < 1 || version > kVersion) {
    throw std::runtime_error("invalid_arg: unsupported backup version " + std::to_string(version));
  }
  auto section = [&](const char* key) {
    auto it = backup.find(key);
    return (it != backup.end() && it->is_array()) ? *it : Json::array();
  };

  ImportReport report;
  std::vector<sync::Change> changes;
  changes.reserve(64);

  for (const auto& e : section("favorites")) {
    if (!e.is_object()) continue;
    report.favorites++;
    sync::Change c;
    c.entity = std::string(sync::kEntityFavorites);
    c.entityId = entityKey(e, "fav:");
    c.op = "upsert";
    c.updatedAt = intOr(e, "updatedAt", intOr(e, "addedAt", now));
    // rev 用 updated_at：备份里每条变更的 (entity, id, device, rev) 才唯一，
    // 幂等去重才不会把新版备份（改过名）当成「已经导过」。
    c.rev = c.updatedAt;
    c.deviceId = optString(e, "deviceId").value_or(std::string(deviceId));
    Json payload{{"trackRef", strJson(optString(e, "trackRef"))},
                 {"addedAt", intOr(e, "addedAt", c.updatedAt)}};
    if (e.contains("track") && e.at("track").is_object()) payload["track"] = e.at("track");
    c.payload = std::move(payload);
    changes.push_back(std::move(c));
  }

  for (const auto& e : section("playlists")) {
    if (!e.is_object()) continue;
    auto id = optString(e, "id");
    auto name = optString(e, "name");
    auto sortKey = optString(e, "sortKey");
    if (!id || !name || !sortKey) {
      report.failed++;
      report.firstError = "playlist entry missing id/name/sortKey";
      continue;
    }
    report.playlists++;
    sync::Change c;
    c.entity = std::string(sync::kEntityPlaylists);
    c.entityId = *id;
    c.op = "upsert";
    c.updatedAt = intOr(e, "updatedAt", intOr(e, "createdAt", now));
    // rev 用 updated_at：备份里每条变更的 (entity, id, device, rev) 才唯一，
    // 幂等去重才不会把新版备份（改过名）当成「已经导过」。
    c.rev = c.updatedAt;
    c.deviceId = optString(e, "deviceId").value_or(std::string(deviceId));
    c.payload = Json{{"id", *id},
                     {"name", *name},
                     {"sortKey", *sortKey},
                     {"createdAt", intOr(e, "createdAt", c.updatedAt)}};
    changes.push_back(std::move(c));
  }

  for (const auto& e : section("playlistItems")) {
    if (!e.is_object()) continue;
    auto id = optString(e, "id");
    auto playlistId = optString(e, "playlistId");
    auto sortKey = optString(e, "sortKey");
    if (!id || !playlistId || !sortKey) {
      report.failed++;
      report.firstError = "playlist item entry missing id/playlistId/sortKey";
      continue;
    }
    report.items++;
    sync::Change c;
    c.entity = std::string(sync::kEntityPlaylistItems);
    c.entityId = *id;
    c.op = "upsert";
    c.updatedAt = intOr(e, "updatedAt", intOr(e, "addedAt", now));
    // rev 用 updated_at：备份里每条变更的 (entity, id, device, rev) 才唯一，
    // 幂等去重才不会把新版备份（改过名）当成「已经导过」。
    c.rev = c.updatedAt;
    c.deviceId = optString(e, "deviceId").value_or(std::string(deviceId));
    Json payload{{"id", *id},
                 {"playlistId", *playlistId},
                 {"trackId", nullptr},
                 {"trackRef", strJson(optString(e, "trackRef"))},
                 {"sortKey", *sortKey},
                 {"addedAt", intOr(e, "addedAt", c.updatedAt)}};
    if (e.contains("track") && e.at("track").is_object()) payload["track"] = e.at("track");
    c.payload = std::move(payload);
    changes.push_back(std::move(c));
  }

  // 收藏 / 歌单 / 条目：走同步那套 LWW，回声进本机 change_log——导入的东西
  // 会继续同步到别的设备。applyChanges 自己开事务。
  if (!changes.empty()) {
    sync::ApplyOptions opts;
    opts.echoToLog = true; // 导入的东西要继续同步出去
    // serverMode 留 false：解析不出曲目如实报 unresolved（不是「转发成功」）。
    auto applied = sync::applyChanges(db, changes, opts);
    report.applied = applied.applied;
    report.stale = applied.stale;
    report.duplicate = applied.duplicate;
    report.unresolved = applied.unresolved;
    report.failed += applied.failed;
    for (const auto& o : applied.outcomes) {
      if (o.status == sync::ApplyStatus::kFailed && report.firstError.empty()) {
        report.firstError = o.error;
      }
    }
  }

  // 历史：按 (trackRef, playedAt, deviceId) 去重后追加；进度：updated_at LWW。
  auto txn = db.begin();
  for (const auto& e : section("playHistory")) {
    if (!e.is_object()) continue;
    report.history++;
    const auto playedAt = intOr(e, "playedAt", 0);
    auto trackRef = optString(e, "trackRef");
    const auto dev = optString(e, "deviceId").value_or(std::string(deviceId));
    {
      auto find = db.prepare(
          "SELECT 1 FROM play_history WHERE track_ref IS ? AND played_at = ? AND device_id = ? "
          "LIMIT 1");
      if (trackRef) find.bindText(1, *trackRef); else find.bindNull(1);
      find.bindInt64(2, playedAt);
      find.bindText(3, dev);
      if (find.step()) continue; // 已经有了
    }
    std::optional<std::string> trackId;
    if (e.contains("track") && e.at("track").is_object()) {
      trackId = db::resolveTrack(db, e.at("track"));
    }
    if (!trackRef && !trackId) {
      // 既没有引用也解析不出曲目：这条历史落不下（track_id / track_ref 至少要一个）。
      continue;
    }
    db::appendHistory(db, trackId, trackRef, playedAt, intOr(e, "positionMs", 0), dev);
    report.historyAdded++;
  }
  for (const auto& e : section("playState")) {
    if (!e.is_object() || !e.contains("track") || !e.at("track").is_object()) continue;
    report.playStates++;
    auto trackId = db::resolveTrack(db, e.at("track"));
    if (!trackId) continue; // 本机没这首，进度落不下（play_state.track_id 非空）
    const auto updatedAt = intOr(e, "updatedAt", now);
    auto existing = db::getPlayState(db, *trackId);
    if (existing && existing->updatedAt >= updatedAt) continue;
    db::savePlayState(db, *trackId, intOr(e, "positionMs", 0), updatedAt,
                      optString(e, "deviceId").value_or(std::string(deviceId)));
    report.playStatesApplied++;
  }
  txn.commit();
  return report;
}

} // namespace yinxia::backup
