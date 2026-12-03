#include "scan/remote_scan.h"

#include <fstream>

#ifdef _WIN32
#include <windows.h>
#endif

#ifndef YINXIA_NO_TAGLIB
#include <taglib/fileref.h>
#endif

#include "cover/cover_cache.h"
#include "db/repo_roots.h"
#include "ffi/event_bus.h"
#include "ffi/handlers_common.h"
#include "meta/sparse_stream.h"
#include "meta/track_builder.h"
#include "scan/scanner.h"
#include "util/paths.h"
#include "util/uuidv7.h"
#include "yx/context.h"

namespace yinxia::scan {
using namespace core::ffi;
namespace fs = std::filesystem;
namespace {
constexpr int64_t kMaxProbe = 8 * 1024 * 1024;

bool relative(std::string_view path, bool allowEmpty = false) {
  if (path.empty()) return allowEmpty;
  if (path.find_first_of("\\:") != path.npos || path.find('\0') != path.npos ||
      path.ends_with('/')) return false;
  while (!path.empty()) {
    auto slash = path.find('/');
    auto part = path.substr(0, slash);
    if (part.empty() || part == "." || part == "..") return false;
    if (slash == path.npos) break;
    path.remove_prefix(slash + 1);
  }
  return true;
}

fs::path resolvedProbePath(const fs::path& path) {
#ifdef _WIN32
  // MinGW 的 canonical 对混用分隔符和长路径不可靠，用句柄解析重解析点。
  const auto input = util::win32Extended(path);
  const HANDLE handle = CreateFileW(input.c_str(), 0,
      FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
      nullptr, OPEN_EXISTING, FILE_FLAG_BACKUP_SEMANTICS, nullptr);
  if (handle == INVALID_HANDLE_VALUE) return {};
  const auto size = GetFinalPathNameByHandleW(handle, nullptr, 0, FILE_NAME_NORMALIZED);
  std::wstring buffer(size, L'\0');
  const auto written = size == 0 ? 0 :
      GetFinalPathNameByHandleW(handle, buffer.data(), size, FILE_NAME_NORMALIZED);
  CloseHandle(handle);
  if (written == 0 || written >= size) return {};
  buffer.resize(written);
  return fs::path(buffer);
#else
  std::error_code ec;
  return fs::canonical(path, ec);
#endif
}

std::string loadProbe(const fs::path& dir, const std::string& raw, int64_t limit) {
  if (dir.empty() || limit < 0) throw std::runtime_error("invalid_arg: invalid probe");
  std::error_code ec;
  const auto parent = resolvedProbePath(dir);
  if (parent.empty()) throw std::runtime_error("io_error: probe directory unavailable");
  const auto path = resolvedProbePath(fs::u8path(raw));
  if (path.empty() || path.parent_path() != parent || !fs::is_regular_file(path, ec))
    throw std::runtime_error("invalid_arg: probe file outside scan directory");
  const auto size = fs::file_size(util::win32Extended(path), ec);
  if (ec || size > static_cast<uintmax_t>(limit))
    throw std::runtime_error("invalid_arg: probe exceeds byte limit");
  std::string bytes(static_cast<size_t>(size), '\0');
  std::ifstream in(util::win32Extended(path), std::ios::binary);
  if (!in || !in.read(bytes.data(), static_cast<std::streamsize>(size)))
    throw std::runtime_error("io_error: cannot read probe");
  return bytes;
}
}

Json RemoteScan::begin(const Json& args) {
  if (running() || ctx_.scanner().status().state == ScanState::kRunning)
    throw std::runtime_error("busy: a scan is already running");
  const auto root = db::getRootById(ctx_.db(), requireString(args, "rootId"));
  if (!root) throw std::runtime_error("not_found: root");
  if (root->kind == "local" || !root->enabled || !root->accountId || root->state != "ready")
    throw std::runtime_error("invalid_arg: root is not an authorized remote source");
  index_ = db::loadScanIndex(ctx_.db(), root->id);
  seen_.clear();
  changed_.clear();
  pending_.clear();
  rootId_ = root->id;
  cancelled_ = false;
  began_ = core::CoreContext::nowMs();
  added_ = updated_ = skipped_ = needsMeta_ = 0;
  id_ = util::uuidv7();
  return Json{{"sessionId", id_}};
}

void RemoteScan::check(const Json& args, bool finishing) const {
  if (!running() || requireString(args, "sessionId") != id_)
    throw std::runtime_error("not_found: remote scan");
  if (cancelled_ && !finishing) throw std::runtime_error("cancelled: remote scan");
}

bool RemoteScan::cancel(std::string_view id) {
  if (!running() || (!id.empty() && id != id_)) return false;
  cancelled_ = true;
  return true;
}

Json RemoteScan::status() const {
  return {{"running", running()}, {"state", running() ? "running" : "idle"},
          {"scanId", id_}, {"rootId", rootId_}, {"total", seen_.size()},
          {"scanned", added_ + updated_ + skipped_}, {"added", added_},
          {"updated", updated_}, {"removed", 0}, {"skipped", skipped_},
          {"needsMeta", needsMeta_}, {"startedAt", began_}, {"finishedAt", 0}};
}

Json RemoteScan::diff(const Json& args) {
  check(args);
  const auto it = args.find("entries");
  if (it == args.end() || !it->is_array() || it->size() > 500)
    throw std::runtime_error("invalid_arg: expected up to 500 entries");
  std::vector<FileEntry> files;
  for (const auto& entry : *it) {
    const auto path = requireString(entry, "path");
    const auto size = requireInt(entry, "size");
    if (!relative(path) || size < 0)
      throw std::runtime_error("invalid_arg: invalid remote entry");
    const auto ext = fs::u8path(path).extension().string();
    if (isAudioExtension(ext) && !seen_.contains(path))
      files.push_back({path, size, requireInt(entry, "mtime")});
  }
  auto output = Json::array();
  auto result = diffAgainstIndex(files, index_);
  for (const auto& path : result.seenPaths) seen_.insert(path);
  skipped_ += result.unchanged;
  for (auto& c : result.changed) {
    const auto& path = c.file.relativePath;
    output.push_back({{"path", path}, {"kind", c.kind == ChangeKind::kAdded ? "added" :
        c.kind == ChangeKind::kRevived ? "revived" : "modified"}, {"existingId", c.existingId}});
    changed_.insert_or_assign(path, std::move(c));
  }
  ctx_.events().emitThrottled("scan.progress", id_, status());
  return Json{{"changed", std::move(output)}};
}

Json RemoteScan::parse(const Json& args) {
  check(args);
  const auto it = changed_.find(requireString(args, "path"));
  if (it == changed_.end() || it->second.file.size != requireInt(args, "size") ||
      it->second.file.mtime != requireInt(args, "mtime"))
    throw std::runtime_error("invalid_arg: file does not match remote diff");
  const auto round = requireInt(args, "round");
  if (round < 1 || round > 3) throw std::runtime_error("invalid_arg: invalid probe round");
  const auto chunks = args.find("chunks");
  if (chunks == args.end() || !chunks->is_array() || chunks->size() > 128)
    throw std::runtime_error("invalid_arg: invalid probe chunks");
  const auto& file = it->second.file;
  std::optional<meta::RawTags> tags;
  std::optional<cover::CoverImage> image;
  bool incomplete = false;
#ifndef YINXIA_NO_TAGLIB
  if (!chunks->empty()) {
    if (ctx_.paths.dataDir.empty()) throw std::runtime_error("invalid_arg: no probe directory");
    const auto dir = fs::u8path(ctx_.paths.dataDir) / "cache" / "probe" / id_;
    std::vector<meta::SparseStream::Chunk> available;
    int64_t loaded = 0;
    for (const auto& chunk : *chunks) {
      const auto offset = requireInt(chunk, "offset");
      if (offset < 0 || offset > file.size)
        throw std::runtime_error("invalid_arg: invalid chunk offset");
      auto bytes = loadProbe(dir, requireString(chunk, "file"),
                             std::min(kMaxProbe - loaded, file.size - offset));
      loaded += static_cast<int64_t>(bytes.size());
      // offset_t 在非 Windows 平台是 off_t，armeabi-v7a 上只有 32 位，列表初始化里
      // 的隐式收窄是编译错误；偏移上面已按 file.size 校验过，显式转一次。
      available.push_back({static_cast<TagLib::offset_t>(offset), std::move(bytes)});
    }
    meta::SparseStream stream("probe" + fs::u8path(file.relativePath).extension().string(),
                              file.size, std::move(available));
    TagLib::FileRef ref(&stream);
    tags = meta::tagsFromFileRef(ref);
    image = cover::coverFromFileRef(ref);
    const auto gaps = stream.missing();
    incomplete = !gaps.empty();
    int64_t budget = kMaxProbe - loaded;
    auto ranges = Json::array();
    for (auto [offset, length] : gaps) {
      budget -= length;
      if (budget < 0) break;
      ranges.push_back(Json::array({offset, length}));
    }
    if (incomplete && budget >= 0 && round < 3)
      return Json{{"status", "need"}, {"ranges", std::move(ranges)}};
  }
#endif
  auto built = meta::buildTrack(rootId_, file, tags);
  if (image && ctx_.covers()) {
    if (auto stored = ctx_.covers()->put(*image)) built.input.coverId = stored->coverId;
  }
  pending_.push_back({std::move(built.input), optString(args, "locator")});
  if (it->second.kind == ChangeKind::kAdded) ++added_; else ++updated_;
  changed_.erase(it);
  needsMeta_ += built.needsMeta;
  if (pending_.size() >= 200) flush();
  ctx_.events().emitThrottled("scan.progress", id_, status());
  return Json{{"status", incomplete || built.needsMeta ? "fallback" : "ok"}};
}

void RemoteScan::flush() {
  if (pending_.empty()) return;
  auto tx = ctx_.db().begin();
  const auto now = core::CoreContext::nowMs();
  for (const auto& row : pending_) {
    const auto id = db::upsertFromScan(ctx_.db(), row.input, now, ctx_.deviceId());
    if (!row.locator) continue;
    auto st = ctx_.db().prepare("UPDATE tracks SET locator=? WHERE id=?");
    st.bindText(1, *row.locator);
    st.bindText(2, id);
    st.step();
  }
  tx.commit();
  pending_.clear();
}

Json RemoteScan::folderCover(const Json& args) {
  check(args);
  const auto dir = optString(args, "dir").value_or("");
  if (!relative(dir, true) || ctx_.paths.dataDir.empty())
    throw std::runtime_error("invalid_arg: invalid cover directory");
  if (!ctx_.covers()) return Json::object();
  auto bytes = loadProbe(fs::u8path(ctx_.paths.dataDir) / "cache" / "probe" / id_,
                         requireString(args, "file"), 2 * 1024 * 1024);
  auto format = cover::sniffImageFormat(bytes);
  if (!format) return Json::object();
  const auto stored = ctx_.covers()->put({std::move(bytes), *format, cover::CoverSource::Sidecar, {}});
  if (!stored) return Json::object();
  flush();
  const auto prefix = dir.empty() ? dir : dir + "/";
  auto st = ctx_.db().prepare(
      "UPDATE tracks SET cover_id=? WHERE root_id=? AND cover_id IS NULL AND deleted_at IS NULL "
      "AND substr(path,1,length(?))=? AND instr(substr(path,length(?)+1),'/')=0");
  st.bindText(1, stored->coverId);
  st.bindText(2, rootId_);
  for (int i = 3; i <= 5; ++i) st.bindText(i, prefix);
  st.step();
  return Json::object();
}

Json RemoteScan::finish(const Json& args) {
  check(args, true);
  const bool complete = boolOr(args, "complete", false) && !cancelled_ && changed_.empty();
  auto result = status();
  const auto id = std::exchange(id_, {});
  flush();
  size_t removed = 0;
  if (complete) {
    auto tx = ctx_.db().begin();
    const auto now = core::CoreContext::nowMs();
    removed = db::softDeleteMissing(ctx_.db(), rootId_, seen_, now, ctx_.deviceId()).size();
    auto st = ctx_.db().prepare("UPDATE roots SET last_scan_at=? WHERE id=?");
    st.bindInt64(1, now);
    st.bindText(2, rootId_);
    st.step();
    tx.commit();
  }
  result["running"] = false;
  result["state"] = complete ? "done" : cancelled_ ? "cancelled" : "failed";
  result["removed"] = removed;
  result["finishedAt"] = core::CoreContext::nowMs();
  ctx_.events().emit("scan.done", id, result);
  ctx_.events().emit("library.changed", "", Json{{"scope", "tracks"}});
  return result;
}
}
