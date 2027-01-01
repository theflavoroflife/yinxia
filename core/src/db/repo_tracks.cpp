#include "db/repo_tracks.h"

#include <algorithm>
#include <stdexcept>
#include <unordered_map>
#include <utility>

#include "db/repo_changelog.h"
#include "db/track_identity.h"
#include "util/json.h"
#include "util/uuidv7.h"

namespace yinxia::db {
namespace {

std::optional<int64_t> optInt64(const Statement& stmt, int idx) {
  if (stmt.columnIsNull(idx)) return std::nullopt;
  return stmt.columnInt64(idx);
}

std::optional<std::string> optText(const Statement& stmt, int idx) {
  if (stmt.columnIsNull(idx)) return std::nullopt;
  return stmt.columnText(idx);
}

void bindOpt(Statement& stmt, int idx, const std::optional<std::string>& v) {
  if (v) stmt.bindText(idx, *v); else stmt.bindNull(idx);
}

void bindOpt(Statement& stmt, int idx, const std::optional<int64_t>& v) {
  if (v) stmt.bindInt64(idx, *v); else stmt.bindNull(idx);
}

// 查询/插入/更新三处共用同一份列名列表和列序，避免有人改了一处却漏改另一处——
// 真出现偏差的话会表现成"字段对不上/静默取到别的列"这种很难查的 bug。
constexpr const char* kTrackColumns =
    "id, root_id, path, content_id, title, artist, album, album_artist, "
    "track_no, disc_no, year, genre, duration_ms, bitrate, sample_rate, channels, format, "
    "size, mtime, cover_id, source_id, remote_id, added_at, rev, updated_at, device_id, deleted_at, locator";

TrackRecord rowToRecord(const Statement& stmt) {
  TrackRecord r;
  r.id = stmt.columnText(0);
  r.rootId = stmt.columnText(1);
  r.path = stmt.columnText(2);
  r.contentId = optText(stmt, 3);
  r.title = stmt.columnText(4);
  r.artist = stmt.columnText(5);
  r.album = stmt.columnText(6);
  r.albumArtist = stmt.columnText(7);
  r.trackNo = optInt64(stmt, 8);
  r.discNo = optInt64(stmt, 9);
  r.year = optInt64(stmt, 10);
  r.genre = optText(stmt, 11);
  r.durationMs = stmt.columnInt64(12);
  r.bitrate = optInt64(stmt, 13);
  r.sampleRate = optInt64(stmt, 14);
  r.channels = optInt64(stmt, 15);
  r.format = optText(stmt, 16);
  r.size = stmt.columnInt64(17);
  r.mtime = stmt.columnInt64(18);
  r.coverId = optText(stmt, 19);
  r.sourceId = optText(stmt, 20);
  r.remoteId = optText(stmt, 21);
  r.addedAt = stmt.columnInt64(22);
  r.rev = stmt.columnInt64(23);
  r.updatedAt = stmt.columnInt64(24);
  r.deviceId = stmt.columnText(25);
  r.deletedAt = optInt64(stmt, 26);
  r.locator = optText(stmt, 27);
  return r;
}

const char* sortColumn(TrackSortField field) {
  switch (field) {
    case TrackSortField::kAddedAt: return "added_at";
    case TrackSortField::kTitle: return "title";
    case TrackSortField::kArtist: return "artist";
    case TrackSortField::kAlbum: return "album";
    case TrackSortField::kDurationMs: return "duration_ms";
    case TrackSortField::kRandom: break;
  }
  // 不可达：kRandom 在 queryPage 里走确定性哈希分支，其余列都在上面。
  throw std::invalid_argument("repo_tracks: unknown TrackSortField");
}

// FNV-1a-32 + Murmur3 fmix32：和 Dart 侧 dailyShuffleKey 字节级一致，
// 让电脑 / 手机与网页端在同一天按同一个顺序展示「每日随机」曲库。
uint32_t dailyShuffleKey(int64_t seed, std::string_view id) {
  uint32_t h = 2166136261u;
  auto mix = [&h](uint8_t b) {
    h ^= b;
    h *= 16777619u;
  };
  const auto s = static_cast<uint64_t>(seed);
  for (int i = 0; i < 8; ++i) {
    mix(static_cast<uint8_t>((s >> (i * 8)) & 0xffu));
  }
  for (unsigned char c : id) {
    mix(c);
  }
  h ^= h >> 16;
  h *= 0x85ebca6bu;
  h ^= h >> 13;
  h *= 0xc2b2ae35u;
  h ^= h >> 16;
  return h;
}

// 拼 WHERE 子句，并提供配套的 bind 函数——count 查询和分页查询共用同一份，
// 保证两边的过滤条件永远一致，不会出现"总数和列表对不上"的 bug。
std::string buildWhere(const TrackFilter& filter) {
  std::string sql = "deleted_at IS NULL";
  if (filter.dedupe) {
    sql += " AND id IN (SELECT id FROM (SELECT t.id, ROW_NUMBER() OVER ("
           "PARTITION BY COALESCE(t.group_key, 'id:' || t.id) "
           "ORDER BY EXISTS(SELECT 1 FROM track_cache c WHERE c.track_id=t.id "
           "AND c.src_mtime=t.mtime) DESC, COALESCE(r.priority,100) ASC, "
           "t.bitrate DESC, t.id ASC) AS n FROM tracks t LEFT JOIN roots r ON r.id=t.root_id "
           "WHERE t.deleted_at IS NULL) ranked WHERE n=1)";
  }
  if (filter.rootId) sql += " AND root_id = ?";
  if (filter.sourceKind) {
    if (!filter.sourceKind->empty() && (*filter.sourceKind)[0] == '!') {
      sql += " AND root_id IN (SELECT id FROM roots WHERE kind != ?)";
    } else {
      sql += " AND root_id IN (SELECT id FROM roots WHERE kind = ?)";
    }
  }
  if (filter.search) sql += " AND yx_match(?, title, artist, album) = 1";
  // 精确键走 = 匹配，且列序 (album_artist, album) 与 ix_tracks_album 一致，
  // 艺术家页那一下能吃上同一个索引的前缀。
  if (filter.albumArtist) sql += " AND album_artist = ?";
  if (filter.album) sql += " AND album = ?";
  if (filter.artist) sql += " AND artist = ?";
  return sql;
}

int bindWhere(Statement& stmt, const TrackFilter& filter, int nextIndex) {
  if (filter.rootId) {
    stmt.bindText(nextIndex++, *filter.rootId);
  }
  if (filter.sourceKind) {
    const auto& sk = *filter.sourceKind;
    stmt.bindText(nextIndex++, (!sk.empty() && sk[0] == '!') ? sk.substr(1) : sk);
  }
  if (filter.search) {
    stmt.bindText(nextIndex++, *filter.search);
  }
  if (filter.albumArtist) {
    stmt.bindText(nextIndex++, *filter.albumArtist);
  }
  if (filter.album) {
    stmt.bindText(nextIndex++, *filter.album);
  }
  if (filter.artist) {
    stmt.bindText(nextIndex++, *filter.artist);
  }
  return nextIndex;
}

} // namespace

std::string upsertFromScan(Database& db,
                            const ScanTrackInput& in,
                            int64_t now,
                            std::string_view deviceId) {
  std::string id;
  int64_t newRev = 0;
  bool isNew = true;
  const auto groupKey = groupKeyOf(
      in.sourceId ? std::optional<std::string_view>(*in.sourceId) : std::nullopt,
      in.remoteId ? std::optional<std::string_view>(*in.remoteId) : std::nullopt,
      in.contentId ? std::optional<std::string_view>(*in.contentId) : std::nullopt,
      in.albumArtist, in.artist, in.album, in.title, in.durationMs);
  {
    auto findStmt = db.prepare("SELECT id, rev FROM tracks WHERE root_id = ? AND path = ?");
    findStmt.bindText(1, in.rootId);
    findStmt.bindText(2, in.path);
    if (findStmt.step()) {
      id = findStmt.columnText(0);
      newRev = findStmt.columnInt64(1) + 1;
      isNew = false;
    } else {
      id = util::uuidv7();
      newRev = 0;
      isNew = true;
    }
  }

  if (isNew) {
    auto ins = db.prepare(
        "INSERT INTO tracks (id, root_id, path, content_id, title, artist, album, album_artist, "
        "track_no, disc_no, year, genre, duration_ms, bitrate, sample_rate, channels, format, "
        "size, mtime, cover_id, source_id, remote_id, added_at, rev, updated_at, device_id, deleted_at, group_key) "
        "VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, NULL, ?)");
    ins.bindText(1, id);
    ins.bindText(2, in.rootId);
    ins.bindText(3, in.path);
    bindOpt(ins, 4, in.contentId);
    ins.bindText(5, in.title);
    ins.bindText(6, in.artist);
    ins.bindText(7, in.album);
    ins.bindText(8, in.albumArtist);
    bindOpt(ins, 9, in.trackNo);
    bindOpt(ins, 10, in.discNo);
    bindOpt(ins, 11, in.year);
    bindOpt(ins, 12, in.genre);
    ins.bindInt64(13, in.durationMs);
    bindOpt(ins, 14, in.bitrate);
    bindOpt(ins, 15, in.sampleRate);
    bindOpt(ins, 16, in.channels);
    bindOpt(ins, 17, in.format);
    ins.bindInt64(18, in.size);
    ins.bindInt64(19, in.mtime);
    bindOpt(ins, 20, in.coverId);
    bindOpt(ins, 21, in.sourceId);
    bindOpt(ins, 22, in.remoteId);
    ins.bindInt64(23, now);
    ins.bindInt64(24, newRev);
    ins.bindInt64(25, now);
    ins.bindText(26, deviceId);
    ins.bindText(27, groupKey);
    ins.step();
  } else {
    // source_id / remote_id 只有下载入库那一路知道，扫描器给的永远是空。
    // 下载来的文件被改过标签（mtime 变了）再扫一遍时，空值不能把来源冲掉——
    // 否则"来自 Jamendo"没了，download.removeAlbum 也找不着这首去打墓碑。
    auto upd = db.prepare(
        "UPDATE tracks SET content_id=?, title=?, artist=?, album=?, album_artist=?, track_no=?, "
        "disc_no=?, year=?, genre=?, duration_ms=?, bitrate=?, sample_rate=?, channels=?, format=?, "
        "size=?, mtime=?, cover_id=?, source_id=COALESCE(?, source_id), "
        "remote_id=COALESCE(?, remote_id), group_key=?, rev=?, updated_at=?, device_id=?, "
        "deleted_at=NULL WHERE id=?");
    bindOpt(upd, 1, in.contentId);
    upd.bindText(2, in.title);
    upd.bindText(3, in.artist);
    upd.bindText(4, in.album);
    upd.bindText(5, in.albumArtist);
    bindOpt(upd, 6, in.trackNo);
    bindOpt(upd, 7, in.discNo);
    bindOpt(upd, 8, in.year);
    bindOpt(upd, 9, in.genre);
    upd.bindInt64(10, in.durationMs);
    bindOpt(upd, 11, in.bitrate);
    bindOpt(upd, 12, in.sampleRate);
    bindOpt(upd, 13, in.channels);
    bindOpt(upd, 14, in.format);
    upd.bindInt64(15, in.size);
    upd.bindInt64(16, in.mtime);
    bindOpt(upd, 17, in.coverId);
    bindOpt(upd, 18, in.sourceId);
    bindOpt(upd, 19, in.remoteId);
    upd.bindText(20, groupKey);
    upd.bindInt64(21, newRev);
    upd.bindInt64(22, now);
    upd.bindText(23, deviceId);
    upd.bindText(24, id);
    upd.step();
  }

  Json snapshot = {
      {"id", id}, {"rootId", in.rootId}, {"path", in.path},
      {"title", in.title}, {"artist", in.artist}, {"album", in.album},
  };
  append(db, "tracks", id, ChangeOp::kUpsert, newRev, now, deviceId, snapshot);
  return id;
}

bool upsertFromCatalog(Database& db,
                       const ScanTrackInput& in,
                       std::string_view locator,
                       int64_t now,
                       std::string_view deviceId,
                       bool allowRevive) {
  const auto groupKey = groupKeyOf(
      in.sourceId ? std::optional<std::string_view>(*in.sourceId) : std::nullopt,
      in.remoteId ? std::optional<std::string_view>(*in.remoteId) : std::nullopt,
      in.contentId ? std::optional<std::string_view>(*in.contentId) : std::nullopt,
      in.albumArtist, in.artist, in.album, in.title, in.durationMs);

  std::string existingId;
  int64_t existingRev = 0;
  bool found = false;
  {
    auto findStmt = db.prepare(
        "SELECT id, rev, size, mtime, locator, deleted_at FROM tracks WHERE root_id = ? AND path = ?");
    findStmt.bindText(1, in.rootId);
    findStmt.bindText(2, in.path);
    if (findStmt.step()) {
      found = true;
      existingId = findStmt.columnText(0);
      existingRev = findStmt.columnInt64(1);
      const int64_t curSize = findStmt.columnInt64(2);
      const int64_t curMtime = findStmt.columnInt64(3);
      const auto curLocator = optText(findStmt, 4);
      const auto curDeleted = optInt64(findStmt, 5);
      if (curDeleted && !allowRevive) {
        return false;
      }
      // 存活且文件属性与 locator 完全一致：跳过写入，避免无意义的磁盘刷写。
      if (!curDeleted && curSize == in.size && curMtime == in.mtime &&
          curLocator && *curLocator == locator) {
        return false;
      }
    }
  }

  if (!found) {
    const auto id = util::uuidv7();
    auto ins = db.prepare(
        "INSERT INTO tracks (id, root_id, path, content_id, title, artist, album, album_artist, "
        "track_no, disc_no, year, genre, duration_ms, bitrate, sample_rate, channels, format, "
        "size, mtime, cover_id, source_id, remote_id, added_at, rev, updated_at, device_id, "
        "deleted_at, locator, group_key) "
        "VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, NULL, ?, ?, ?, 0, ?, ?, "
        "NULL, ?, ?)");
    ins.bindText(1, id);
    ins.bindText(2, in.rootId);
    ins.bindText(3, in.path);
    bindOpt(ins, 4, in.contentId);
    ins.bindText(5, in.title);
    ins.bindText(6, in.artist);
    ins.bindText(7, in.album);
    ins.bindText(8, in.albumArtist);
    bindOpt(ins, 9, in.trackNo);
    bindOpt(ins, 10, in.discNo);
    bindOpt(ins, 11, in.year);
    bindOpt(ins, 12, in.genre);
    ins.bindInt64(13, in.durationMs);
    bindOpt(ins, 14, in.bitrate);
    bindOpt(ins, 15, in.sampleRate);
    bindOpt(ins, 16, in.channels);
    bindOpt(ins, 17, in.format);
    ins.bindInt64(18, in.size);
    ins.bindInt64(19, in.mtime);
    bindOpt(ins, 20, in.sourceId);
    bindOpt(ins, 21, in.remoteId);
    ins.bindInt64(22, now);
    ins.bindInt64(23, now);
    ins.bindText(24, deviceId);
    ins.bindText(25, locator);
    ins.bindText(26, groupKey);
    ins.step();
    return true;
  }

  auto upd = db.prepare(
      "UPDATE tracks SET content_id=COALESCE(?, content_id), title=?, artist=?, album=?, "
      "album_artist=?, track_no=?, disc_no=?, year=?, genre=?, duration_ms=?, bitrate=?, "
      "sample_rate=?, channels=?, format=?, size=?, mtime=?, locator=?, "
      "source_id=COALESCE(?, source_id), remote_id=COALESCE(?, remote_id), group_key=?, "
      "rev=?, updated_at=?, device_id=?, deleted_at=NULL WHERE id=?");
  bindOpt(upd, 1, in.contentId);
  upd.bindText(2, in.title);
  upd.bindText(3, in.artist);
  upd.bindText(4, in.album);
  upd.bindText(5, in.albumArtist);
  bindOpt(upd, 6, in.trackNo);
  bindOpt(upd, 7, in.discNo);
  bindOpt(upd, 8, in.year);
  bindOpt(upd, 9, in.genre);
  upd.bindInt64(10, in.durationMs);
  bindOpt(upd, 11, in.bitrate);
  bindOpt(upd, 12, in.sampleRate);
  bindOpt(upd, 13, in.channels);
  bindOpt(upd, 14, in.format);
  upd.bindInt64(15, in.size);
  upd.bindInt64(16, in.mtime);
  upd.bindText(17, locator);
  bindOpt(upd, 18, in.sourceId);
  bindOpt(upd, 19, in.remoteId);
  upd.bindText(20, groupKey);
  upd.bindInt64(21, existingRev + 1);
  upd.bindInt64(22, now);
  upd.bindText(23, deviceId);
  upd.bindText(24, existingId);
  upd.step();
  return true;
}

int64_t updateTags(Database& db,
                   std::string_view id,
                   const TagFields& fields,
                   std::optional<int64_t> newSize,
                   std::optional<int64_t> newMtime,
                   int64_t now,
                   std::string_view deviceId) {
  auto existing = getById(db, id);
  if (!existing) {
    throw std::runtime_error("repo_tracks: track not found: " + std::string(id));
  }
  // 先算合并后的值再写：快照和行要是同一份。
  TrackRecord next = *existing;
  auto pickStr = [](std::string& into, const std::optional<std::string>& v) {
    if (v) into = *v;
  };
  pickStr(next.title, fields.title);
  pickStr(next.artist, fields.artist);
  pickStr(next.album, fields.album);
  pickStr(next.albumArtist, fields.albumArtist);
  if (fields.genre) {
    // 风格列是可空的：空串 = 清掉 = NULL，和扫描器读到「没有风格」时一致。
    next.genre = fields.genre->empty() ? std::nullopt : fields.genre;
  }
  auto pickInt = [](std::optional<int64_t>& into, const std::optional<int64_t>& v) {
    if (!v) return;
    into = (*v <= 0) ? std::nullopt : v;
  };
  pickInt(next.trackNo, fields.trackNo);
  pickInt(next.discNo, fields.discNo);
  pickInt(next.year, fields.year);
  if (newSize) next.size = *newSize;
  if (newMtime) next.mtime = *newMtime;
  const auto groupKey = groupKeyOf(
      next.sourceId ? std::optional<std::string_view>(*next.sourceId) : std::nullopt,
      next.remoteId ? std::optional<std::string_view>(*next.remoteId) : std::nullopt,
      next.contentId ? std::optional<std::string_view>(*next.contentId) : std::nullopt,
      next.albumArtist, next.artist, next.album, next.title, next.durationMs);
  int64_t newRev = existing->rev + 1;

  auto upd = db.prepare(
      "UPDATE tracks SET title=?, artist=?, album=?, album_artist=?, genre=?, track_no=?, disc_no=?, "
      "year=?, size=?, mtime=?, group_key=?, rev=?, updated_at=?, device_id=? WHERE id=?");
  upd.bindText(1, next.title);
  upd.bindText(2, next.artist);
  upd.bindText(3, next.album);
  upd.bindText(4, next.albumArtist);
  bindOpt(upd, 5, next.genre);
  bindOpt(upd, 6, next.trackNo);
  bindOpt(upd, 7, next.discNo);
  bindOpt(upd, 8, next.year);
  upd.bindInt64(9, next.size);
  upd.bindInt64(10, next.mtime);
  upd.bindText(11, groupKey);
  upd.bindInt64(12, newRev);
  upd.bindInt64(13, now);
  upd.bindText(14, deviceId);
  upd.bindText(15, id);
  upd.step();

  auto optJson = [](const auto& o) -> Json { return o ? Json(*o) : Json(nullptr); };
  Json snapshot = {
      {"id", next.id}, {"rootId", next.rootId}, {"path", next.path},
      {"title", next.title}, {"artist", next.artist}, {"album", next.album},
      {"albumArtist", next.albumArtist}, {"genre", optJson(next.genre)},
      {"trackNo", optJson(next.trackNo)}, {"discNo", optJson(next.discNo)},
      {"year", optJson(next.year)},
  };
  append(db, "tracks", next.id, ChangeOp::kUpsert, newRev, now, deviceId, snapshot);
  return newRev;
}

std::vector<std::string> softDeleteBySource(Database& db,
                                             std::string_view sourceId,
                                             std::string_view remoteId,
                                             int64_t now,
                                             std::string_view deviceId) {
  // 和 softDeleteMissing 同一套墓碑写法（deleted_at + rev+1 + change_log），
  // 只是筛选条件换成"从哪个曲源下下来的"。
  std::vector<std::string> deletedIds;
  auto updateStmt = db.prepare(
      "UPDATE tracks SET deleted_at = ?, rev = ?, updated_at = ?, device_id = ? "
      "WHERE id = ?");
  auto stmt = db.prepare(
      "SELECT id, rev FROM tracks WHERE source_id = ? AND remote_id = ? AND deleted_at IS NULL");
  stmt.bindText(1, sourceId);
  stmt.bindText(2, remoteId);
  while (stmt.step()) {
    const std::string id = stmt.columnText(0);
    const int64_t newRev = stmt.columnInt64(1) + 1;
    updateStmt.reset();
    updateStmt.bindInt64(1, now);
    updateStmt.bindInt64(2, newRev);
    updateStmt.bindInt64(3, now);
    updateStmt.bindText(4, deviceId);
    updateStmt.bindText(5, id);
    updateStmt.step();
    append(db, "tracks", id, ChangeOp::kDelete, newRev, now, deviceId);
    deletedIds.push_back(id);
  }
  return deletedIds;
}

std::vector<std::string> softDeleteMissing(Database& db,
                                            std::string_view rootId,
                                            const std::unordered_set<std::string>& seenPaths,
                                            int64_t now,
                                            std::string_view deviceId,
                                            bool writeChangelog) {
  struct Candidate { std::string id; std::string path; int64_t rev; };
  std::vector<Candidate> candidates;
  {
    auto stmt = db.prepare("SELECT id, path, rev FROM tracks WHERE root_id = ? AND deleted_at IS NULL");
    stmt.bindText(1, rootId);
    while (stmt.step()) {
      candidates.push_back({stmt.columnText(0), stmt.columnText(1), stmt.columnInt64(2)});
    }
  }

  std::vector<std::string> deletedIds;
  if (candidates.empty()) return deletedIds;

  auto updateStmt = db.prepare(
      "UPDATE tracks SET deleted_at = ?, rev = ?, updated_at = ?, device_id = ? WHERE id = ?");
  for (const auto& c : candidates) {
    if (seenPaths.count(c.path) > 0) continue;
    int64_t newRev = c.rev + 1;
    updateStmt.reset();
    updateStmt.bindInt64(1, now);
    updateStmt.bindInt64(2, newRev);
    updateStmt.bindInt64(3, now);
    updateStmt.bindText(4, deviceId);
    updateStmt.bindText(5, c.id);
    updateStmt.step();

    if (writeChangelog) {
      append(db, "tracks", c.id, ChangeOp::kDelete, newRev, now, deviceId);
    }
    deletedIds.push_back(c.id);
  }
  return deletedIds;
}

std::unordered_map<std::string, ScanIndexEntry> loadScanIndex(Database& db,
                                                              std::string_view rootId) {
  std::unordered_map<std::string, ScanIndexEntry> index;
  auto stmt = db.prepare(
      "SELECT path, id, size, mtime, deleted_at FROM tracks WHERE root_id = ?");
  stmt.bindText(1, rootId);
  while (stmt.step()) {
    ScanIndexEntry entry;
    entry.id = stmt.columnText(1);
    entry.size = stmt.columnInt64(2);
    entry.mtime = stmt.columnInt64(3);
    entry.deleted = !stmt.columnIsNull(4);
    index.emplace(stmt.columnText(0), std::move(entry));
  }
  return index;
}

std::optional<TrackRecord> getById(Database& db, std::string_view id) {
  auto stmt = db.prepare(std::string("SELECT ") + kTrackColumns + " FROM tracks WHERE id = ?");
  stmt.bindText(1, id);
  if (!stmt.step()) return std::nullopt;
  return rowToRecord(stmt);
}

std::vector<TrackRecord> getByIds(Database& db, const std::vector<std::string>& ids) {
  if (ids.empty()) return {};
  std::string sql = std::string("SELECT ") + kTrackColumns + " FROM tracks WHERE id IN (?";
  for (size_t i = 1; i < ids.size(); ++i) sql += ",?";
  sql += ")";
  auto stmt = db.prepare(sql);
  int index = 1;
  for (const auto& id : ids) stmt.bindText(index++, id);

  std::vector<TrackRecord> tracks;
  while (stmt.step()) tracks.push_back(rowToRecord(stmt));
  return tracks;
}

TrackPage queryPage(Database& db,
                     const TrackFilter& filter,
                     const TrackSort& sort,
                     int64_t offset,
                     int64_t limit) {
  std::string where = buildWhere(filter);

  if (sort.field == TrackSortField::kRandom) {
    TrackPage page;
    std::vector<std::pair<uint32_t, std::string>> keyed;
    {
      auto stmt = db.prepare("SELECT id FROM tracks WHERE " + where);
      bindWhere(stmt, filter, 1);
      while (stmt.step()) {
        std::string id = stmt.columnText(0);
        uint32_t key = dailyShuffleKey(sort.seed, id);
        keyed.emplace_back(key, std::move(id));
      }
    }
    page.total = static_cast<int64_t>(keyed.size());
    if (offset < 0) offset = 0;
    if (limit <= 0 || offset >= page.total) return page;

    const auto cmp = [desc = sort.descending](
                         const std::pair<uint32_t, std::string>& a,
                         const std::pair<uint32_t, std::string>& b) {
      if (a.first != b.first) return desc ? (a.first > b.first) : (a.first < b.first);
      return a.second < b.second;
    };
    const size_t begin = static_cast<size_t>(offset);
    const size_t end = std::min(keyed.size(), begin + static_cast<size_t>(limit));
    std::partial_sort(keyed.begin(), keyed.begin() + static_cast<std::ptrdiff_t>(end),
                      keyed.end(), cmp);

    std::vector<std::string> pageIds;
    pageIds.reserve(end - begin);
    for (size_t i = begin; i < end; ++i) {
      pageIds.push_back(keyed[i].second);
    }
    std::unordered_map<std::string, TrackRecord> byId;
    for (auto& rec : getByIds(db, pageIds)) {
      byId.emplace(rec.id, std::move(rec));
    }
    page.items.reserve(pageIds.size());
    for (const auto& id : pageIds) {
      if (auto it = byId.find(id); it != byId.end()) {
        page.items.push_back(std::move(it->second));
      }
    }
    return page;
  }

  TrackPage page;
  {
    auto cstmt = db.prepare("SELECT COUNT(*) FROM tracks WHERE " + where);
    bindWhere(cstmt, filter, 1);
    cstmt.step();
    page.total = cstmt.columnInt64(0);
  }

  // 末尾补 id：同名/同专辑/同时长的行排序键相同，SQLite 不保证它们在不同
  // OFFSET 之间顺序一致，翻页时就会有行重复出现、有行永远看不到。
  std::string orderBy = std::string(sortColumn(sort.field)) +
                        (sort.descending ? " DESC" : " ASC") + ", id ASC";
  std::string sql = std::string("SELECT ") + kTrackColumns + " FROM tracks WHERE " + where +
                     " ORDER BY " + orderBy + " LIMIT ? OFFSET ?";
  auto pstmt = db.prepare(sql);
  int idx = bindWhere(pstmt, filter, 1);
  pstmt.bindInt64(idx++, limit);
  pstmt.bindInt64(idx++, offset);
  while (pstmt.step()) {
    page.items.push_back(rowToRecord(pstmt));
  }
  return page;
}

std::vector<TrackRecord> alternates(Database& db, std::string_view trackId) {
  auto keyStmt = db.prepare("SELECT group_key FROM tracks WHERE id=? AND deleted_at IS NULL");
  keyStmt.bindText(1, trackId);
  if (!keyStmt.step()) return {};
  const auto key = keyStmt.columnText(0);
  auto stmt = db.prepare(std::string("SELECT ") + kTrackColumns +
      " FROM tracks t WHERE t.deleted_at IS NULL AND t.group_key=? "
      "ORDER BY EXISTS(SELECT 1 FROM track_cache c WHERE c.track_id=t.id "
      "AND c.src_mtime=t.mtime) DESC, (SELECT priority FROM roots r WHERE r.id=t.root_id) ASC, "
      "t.bitrate DESC, t.id ASC");
  stmt.bindText(1, key);
  std::vector<TrackRecord> result;
  while (stmt.step()) result.push_back(rowToRecord(stmt));
  return result;
}

} // namespace yinxia::db
