#include "db/repo_downloads.h"

#include <stdexcept>

#include "util/uuidv7.h"

namespace yinxia::db {
namespace {

constexpr const char* kDownloadColumns =
    "id, source_id, remote_id, title, artist, album, url, format, quality, bytes_total, bytes_done, "
    "state, error_code, license, page_url, cover_url, file_path, created_at, updated_at, kind, headers";

std::optional<std::string> optText(const Statement& stmt, int idx) {
  if (stmt.columnIsNull(idx)) return std::nullopt;
  return stmt.columnText(idx);
}

void bindOpt(Statement& stmt, int idx, const std::optional<std::string>& v) {
  if (v) stmt.bindText(idx, *v); else stmt.bindNull(idx);
}

DownloadRecord rowToDownload(const Statement& stmt) {
  DownloadRecord r;
  r.id = stmt.columnText(0);
  r.sourceId = stmt.columnText(1);
  r.remoteId = stmt.columnText(2);
  r.title = stmt.columnText(3);
  r.artist = stmt.columnText(4);
  r.album = stmt.columnText(5);
  r.url = stmt.columnText(6);
  r.format = stmt.columnText(7);
  r.quality = optText(stmt, 8);
  r.bytesTotal = stmt.columnIsNull(9) ? std::nullopt : std::optional<int64_t>(stmt.columnInt64(9));
  r.bytesDone = stmt.columnInt64(10);
  r.state = parseDownloadState(stmt.columnText(11));
  r.errorCode = optText(stmt, 12);
  r.license = optText(stmt, 13);
  r.pageUrl = optText(stmt, 14);
  r.coverUrl = optText(stmt, 15);
  r.filePath = optText(stmt, 16);
  r.createdAt = stmt.columnInt64(17);
  r.updatedAt = stmt.columnInt64(18);
  r.kind = stmt.columnIsNull(19) ? std::string(kDownloadKindSource) : stmt.columnText(19);
  r.headers = optText(stmt, 20);
  return r;
}

// updateProgress/setState/setFilePath 都要先确认行存在——否则 UPDATE 会悄无
// 声息地影响 0 行，调用方以为写成功了。同 repo_playlists 的处理方式。
void requireExists(Database& db, std::string_view id) {
  auto stmt = db.prepare("SELECT 1 FROM downloads WHERE id = ?");
  stmt.bindText(1, id);
  if (!stmt.step()) {
    throw std::runtime_error("repo_downloads: download not found: " + std::string(id));
  }
}

} // namespace

std::string_view toString(DownloadState state) {
  switch (state) {
    case DownloadState::kQueued: return "queued";
    case DownloadState::kRunning: return "running";
    case DownloadState::kPaused: return "paused";
    case DownloadState::kDone: return "done";
    case DownloadState::kFailed: return "failed";
    case DownloadState::kCancelled: return "cancelled";
  }
  throw std::invalid_argument("repo_downloads: unknown DownloadState");
}

DownloadState parseDownloadState(std::string_view text) {
  if (text == "queued") return DownloadState::kQueued;
  if (text == "running") return DownloadState::kRunning;
  if (text == "paused") return DownloadState::kPaused;
  if (text == "done") return DownloadState::kDone;
  if (text == "failed") return DownloadState::kFailed;
  if (text == "cancelled") return DownloadState::kCancelled;
  throw std::invalid_argument("repo_downloads: unknown download state: " + std::string(text));
}

std::string enqueue(Database& db, const DownloadRequest& req, int64_t now) {
  std::string existingId;
  bool existingIsDone = false;
  {
    auto find = db.prepare("SELECT id, state FROM downloads WHERE source_id = ? AND remote_id = ?");
    find.bindText(1, req.sourceId);
    find.bindText(2, req.remoteId);
    if (find.step()) {
      existingId = find.columnText(0);
      existingIsDone = parseDownloadState(find.columnText(1)) == DownloadState::kDone;
    }
  }

  if (!existingId.empty()) {
    if (existingIsDone) return existingId; // 已下好，不重新排队

    auto upd = db.prepare(
        "UPDATE downloads SET title=?, artist=?, album=?, url=?, format=?, quality=?, bytes_total=?, "
        "bytes_done=0, state='queued', error_code=NULL, license=?, page_url=?, cover_url=?, "
        "kind=?, headers=?, updated_at=? WHERE id=?");
    upd.bindText(1, req.title);
    upd.bindText(2, req.artist);
    upd.bindText(3, req.album);
    upd.bindText(4, req.url);
    upd.bindText(5, req.format);
    bindOpt(upd, 6, req.quality);
    if (req.bytesTotal) upd.bindInt64(7, *req.bytesTotal); else upd.bindNull(7);
    bindOpt(upd, 8, req.license);
    bindOpt(upd, 9, req.pageUrl);
    bindOpt(upd, 10, req.coverUrl);
    upd.bindText(11, req.kind);
    bindOpt(upd, 12, req.headers);
    upd.bindInt64(13, now);
    upd.bindText(14, existingId);
    upd.step();
    return existingId;
  }

  std::string id = util::uuidv7();
  auto ins = db.prepare(
      "INSERT INTO downloads (id, source_id, remote_id, title, artist, album, url, format, quality, "
      "bytes_total, bytes_done, state, error_code, license, page_url, cover_url, file_path, "
      "created_at, updated_at, kind, headers) "
      "VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 0, 'queued', NULL, ?, ?, ?, NULL, ?, ?, ?, ?)");
  ins.bindText(1, id);
  ins.bindText(2, req.sourceId);
  ins.bindText(3, req.remoteId);
  ins.bindText(4, req.title);
  ins.bindText(5, req.artist);
  ins.bindText(6, req.album);
  ins.bindText(7, req.url);
  ins.bindText(8, req.format);
  bindOpt(ins, 9, req.quality);
  if (req.bytesTotal) ins.bindInt64(10, *req.bytesTotal); else ins.bindNull(10);
  bindOpt(ins, 11, req.license);
  bindOpt(ins, 12, req.pageUrl);
  bindOpt(ins, 13, req.coverUrl);
  ins.bindInt64(14, now);
  ins.bindInt64(15, now);
  ins.bindText(16, req.kind);
  bindOpt(ins, 17, req.headers);
  ins.step();
  return id;
}

void updateProgress(Database& db,
                     std::string_view id,
                     int64_t bytesDone,
                     std::optional<int64_t> bytesTotal,
                     int64_t now) {
  requireExists(db, id);
  if (bytesTotal) {
    auto upd = db.prepare(
        "UPDATE downloads SET bytes_done = ?, bytes_total = ?, updated_at = ? WHERE id = ?");
    upd.bindInt64(1, bytesDone);
    upd.bindInt64(2, *bytesTotal);
    upd.bindInt64(3, now);
    upd.bindText(4, id);
    upd.step();
  } else {
    auto upd = db.prepare("UPDATE downloads SET bytes_done = ?, updated_at = ? WHERE id = ?");
    upd.bindInt64(1, bytesDone);
    upd.bindInt64(2, now);
    upd.bindText(3, id);
    upd.step();
  }
}

void setState(Database& db,
               std::string_view id,
               DownloadState state,
               std::optional<std::string_view> errorCode,
               int64_t now) {
  requireExists(db, id);
  auto upd = db.prepare(
      "UPDATE downloads SET state = ?, error_code = ?, updated_at = ? WHERE id = ?");
  upd.bindText(1, toString(state));
  if (errorCode) upd.bindText(2, *errorCode); else upd.bindNull(2);
  upd.bindInt64(3, now);
  upd.bindText(4, id);
  upd.step();
}

void setFilePath(Database& db, std::string_view id, std::optional<std::string_view> filePath,
                 int64_t now) {
  requireExists(db, id);
  auto upd = db.prepare("UPDATE downloads SET file_path = ?, updated_at = ? WHERE id = ?");
  if (filePath) upd.bindText(1, *filePath); else upd.bindNull(1);
  upd.bindInt64(2, now);
  upd.bindText(3, id);
  upd.step();
}

std::optional<DownloadRecord> getDownloadById(Database& db, std::string_view id) {
  auto stmt = db.prepare(std::string("SELECT ") + kDownloadColumns + " FROM downloads WHERE id = ?");
  stmt.bindText(1, id);
  if (!stmt.step()) return std::nullopt;
  return rowToDownload(stmt);
}

std::optional<DownloadRecord> findByRemote(Database& db,
                                            std::string_view sourceId,
                                            std::string_view remoteId) {
  auto stmt = db.prepare(std::string("SELECT ") + kDownloadColumns +
                          " FROM downloads WHERE source_id = ? AND remote_id = ?");
  stmt.bindText(1, sourceId);
  stmt.bindText(2, remoteId);
  if (!stmt.step()) return std::nullopt;
  return rowToDownload(stmt);
}

std::vector<DownloadRecord> listDownloads(Database& db,
                                           std::optional<DownloadState> state,
                                           int64_t offset,
                                           int64_t limit) {
  std::string sql = std::string("SELECT ") + kDownloadColumns + " FROM downloads";
  if (state) sql += " WHERE state = ?";
  sql += " ORDER BY created_at DESC, id ASC LIMIT ? OFFSET ?";

  auto stmt = db.prepare(sql);
  int idx = 1;
  if (state) stmt.bindText(idx++, toString(*state));
  stmt.bindInt64(idx++, limit);
  stmt.bindInt64(idx++, offset);

  std::vector<DownloadRecord> out;
  while (stmt.step()) out.push_back(rowToDownload(stmt));
  return out;
}

std::vector<DownloadRecord> listOldestQueued(Database& db, int64_t limit) {
  auto stmt = db.prepare(std::string("SELECT ") + kDownloadColumns +
                         " FROM downloads WHERE state = 'queued'"
                         " ORDER BY created_at ASC, id DESC LIMIT ?");
  stmt.bindInt64(1, limit);
  std::vector<DownloadRecord> out;
  while (stmt.step()) out.push_back(rowToDownload(stmt));
  return out;
}

void removeDownload(Database& db, std::string_view id) {
  auto stmt = db.prepare("DELETE FROM downloads WHERE id = ?");
  stmt.bindText(1, id);
  stmt.step();
}

std::vector<DownloadRecord> listDownloadsByAlbum(Database& db,
                                                  std::string_view artist,
                                                  std::string_view album) {
  auto stmt = db.prepare(std::string("SELECT ") + kDownloadColumns +
                         " FROM downloads WHERE artist = ? AND album = ?"
                         " ORDER BY created_at DESC, id ASC");
  stmt.bindText(1, artist);
  stmt.bindText(2, album);
  std::vector<DownloadRecord> out;
  while (stmt.step()) out.push_back(rowToDownload(stmt));
  return out;
}

} // namespace yinxia::db
