#include "scan/scanner.h"

#include <algorithm>
#include <stdexcept>
#include <unordered_set>

#include "db/connection.h"
#include "db/repo_meta.h"
#include "db/repo_roots.h"
#include "db/repo_tracks.h"
#include "ffi/event_bus.h"
#include "scan/parse_pool.h"
#include "scan/walker.h"
#include "util/json.h"
#include "util/log.h"
#include "util/uuidv7.h"

namespace yinxia::scan {
namespace {

// meta 表里按 root 记录"没有标签的曲目数"（§6.1），UI 据此提示补标签。
std::string needsMetaKey(const std::string& rootId) { return "needs_meta:" + rootId; }

const char* stateName(ScanState state) { return scanStateName(state); }

} // namespace

const char* scanStateName(ScanState state) {
  switch (state) {
    case ScanState::kIdle: return "idle";
    case ScanState::kRunning: return "running";
    case ScanState::kDone: return "done";
    case ScanState::kCancelled: return "cancelled";
    case ScanState::kFailed: return "failed";
  }
  return "idle";
}

Scanner::Scanner(core::CoreContext& ctx) : ctx_(ctx) {}

Scanner::~Scanner() {
  cancelFlag_.store(true);
  wait();
}

void Scanner::wait() {
  if (worker_.joinable()) worker_.join();
}

void Scanner::setBatchSize(int64_t size) {
  if (size > 0) batchSize_ = size;
}

ScanStatus Scanner::status() const {
  std::lock_guard<std::mutex> lock(statusMutex_);
  return status_;
}

std::string Scanner::start(const std::vector<std::string>& rootIds) {
  {
    std::lock_guard<std::mutex> lock(statusMutex_);
    if (status_.state == ScanState::kRunning) {
      throw std::runtime_error("busy: a scan is already running");
    }
  }
  // 上一次的线程可能已经跑完但还没 join（状态早在它退出前就写好了）。
  wait();

  // 这里是 handler 线程，dispatch 已经持有 dbMutex，直接用连接。
  auto roots = db::listRoots(ctx_.db());
  std::vector<RootTarget> targets;
  if (rootIds.empty()) {
    for (const auto& r : roots) {
      if (r.enabled && r.kind == "local") targets.push_back({r.id, r.path});
    }
  } else {
    for (const auto& id : rootIds) {
      auto it = std::find_if(roots.begin(), roots.end(),
                             [&id](const db::RootRecord& r) { return r.id == id; });
      if (it == roots.end()) {
        throw std::runtime_error("not_found: root not found: " + id);
      }
      if (it->kind != "local")
        throw std::runtime_error("invalid_arg: remote roots require a remote scan");
      // 显式点名的 root 即便被禁用也扫——用户的意图比那个开关更具体。
      targets.push_back({it->id, it->path});
    }
  }

  auto scanId = util::uuidv7();
  cancelFlag_.store(false);
  {
    std::lock_guard<std::mutex> lock(statusMutex_);
    status_ = ScanStatus{};
    status_.scanId = scanId;
    status_.state = ScanState::kRunning;
    status_.startedAt = core::CoreContext::nowMs();
  }
  worker_ = std::thread([this, scanId, targets]() mutable { run(scanId, std::move(targets)); });
  return scanId;
}

bool Scanner::cancel(std::string_view scanId) {
  std::lock_guard<std::mutex> lock(statusMutex_);
  if (status_.state != ScanState::kRunning) return false;
  if (!scanId.empty() && status_.scanId != scanId) return false;
  cancelFlag_.store(true);
  return true;
}

void Scanner::run(std::string scanId, std::vector<RootTarget> targets) {
  std::string error;
  try {
    ParsePool pool(0, ctx_.covers());
    for (const auto& target : targets) {
      if (cancelled()) break;
      try {
        scanRoot(target, pool);
      } catch (const std::exception& e) {
        // 一个 root 出问题（盘拔了、目录没了）不该拖垮其他 root：记下来接着扫，
        // 最后在 scan.done 里一起报。
        if (!error.empty()) error += "; ";
        error += e.what();
      }
    }
  } catch (const std::exception& e) {
    error = e.what();
  }

  ScanStatus snapshot;
  {
    std::lock_guard<std::mutex> lock(statusMutex_);
    if (!error.empty()) {
      status_.state = ScanState::kFailed;
      status_.error = error;
    } else {
      status_.state = cancelled() ? ScanState::kCancelled : ScanState::kDone;
    }
    status_.finishedAt = core::CoreContext::nowMs();
    status_.currentFile.clear();
    snapshot = status_;
  }

  // §4.3：scan.done 必发且只发一次，取消和失败也走这条路——Dart 侧只需要
  // 监听一个事件就能把 UI 从"扫描中"切回去，用 state 字段区分结局。
  Json payload = {
      {"scanId", scanId},
      {"state", stateName(snapshot.state)},
      {"added", snapshot.added},
      {"updated", snapshot.updated},
      {"removed", snapshot.removed},
      {"skipped", snapshot.unchanged},
      {"skippedEncrypted", snapshot.skippedEncrypted},
      {"needsMeta", snapshot.needsMeta},
      {"total", snapshot.total},
      {"scanned", snapshot.scanned},
      {"elapsedMs", snapshot.finishedAt - snapshot.startedAt},
  };
  if (!snapshot.error.empty()) payload["error"] = snapshot.error;
  ctx_.events().emit("scan.done", scanId, payload);

  if (snapshot.added + snapshot.updated + snapshot.removed > 0) {
    ctx_.events().emit("library.changed", scanId, Json{{"scope", "tracks"}});
  }
}

void Scanner::scanRoot(const RootTarget& target, ParsePool& pool) {
  // 1) 读索引（要锁）。
  std::unordered_map<std::string, db::ScanIndexEntry> index;
  {
    std::lock_guard<std::mutex> lock(ctx_.dbMutex());
    index = db::loadScanIndex(ctx_.db(), target.id);
  }

  // 2) 枚举 + 比对（不锁，纯 IO/CPU）。
  auto walked = walk(target.path, {}, [this] { return cancelled(); });
  auto changes = diffAgainstIndex(walked.files, index);

  int64_t needsMeta = 0;
  {
    std::lock_guard<std::mutex> lock(statusMutex_);
    status_.total += static_cast<int64_t>(walked.files.size());
    status_.skippedEncrypted += walked.skippedEncrypted;
    status_.unchanged += changes.unchanged;
    status_.scanned += changes.unchanged; // 没变的也算处理过了
  }
  emitProgress();

  // 3) 分批 parse + commit。
  const auto batchSize = static_cast<std::size_t>(batchSize_);
  for (std::size_t offset = 0; offset < changes.changed.size(); offset += batchSize) {
    if (cancelled()) break;
    auto end = std::min(offset + batchSize, changes.changed.size());
    std::vector<ChangedFile> batch(changes.changed.begin() + static_cast<long>(offset),
                                   changes.changed.begin() + static_cast<long>(end));

    auto parsed = pool.parse(target.id, target.path, batch, [this] { return cancelled(); });
    commitBatch(target.id, batch, parsed);
    for (const auto& p : parsed) {
      if (p && p->needsMeta) ++needsMeta;
    }
    emitProgress();
  }

  // 4) 收尾：打墓碑 + 记 needs_meta。
  // walk 被中断时 seenPaths 是残缺的，拿它去 softDeleteMissing 会把还没扫到的
  // 曲目全部误删，所以取消路径上一律跳过这一步（§6.1 "取消后已完成部分保留"）。
  if (cancelled() || walked.cancelled) return;

  auto now = core::CoreContext::nowMs();
  std::vector<std::string> removed;
  {
    std::lock_guard<std::mutex> lock(ctx_.dbMutex());
    auto txn = ctx_.db().begin();
    // 同理：有子目录读不动（网络盘半挂、权限）时 seenPaths 也是残缺的，
    // 读不到 ≠ 删掉了。墓碑留到下次完整走完一遍再打。
    if (walked.incomplete) {
      util::logWarn("scan: " + target.path + " 有目录或文件读取失败，本次不清理缺失曲目");
    } else {
      removed = db::softDeleteMissing(ctx_.db(), target.id, changes.seenPaths, now,
                                      ctx_.deviceId());
    }
    db::setMeta(ctx_.db(), needsMetaKey(target.id), std::to_string(needsMeta));
    txn.commit();
  }

  std::lock_guard<std::mutex> lock(statusMutex_);
  status_.removed += static_cast<int64_t>(removed.size());
  status_.needsMeta += needsMeta;
}

void Scanner::commitBatch(const std::string& rootId,
                          const std::vector<ChangedFile>& batch,
                          const std::vector<std::optional<meta::BuildResult>>& parsed) {
  int64_t added = 0;
  int64_t updated = 0;
  int64_t done = 0;
  std::string lastFile;

  auto now = core::CoreContext::nowMs();
  {
    std::lock_guard<std::mutex> lock(ctx_.dbMutex());
    auto txn = ctx_.db().begin();
    for (std::size_t i = 0; i < parsed.size(); ++i) {
      if (!parsed[i]) continue; // 被取消，没轮到它
      db::upsertFromScan(ctx_.db(), parsed[i]->input, now, ctx_.deviceId());
      if (batch[i].kind == ChangeKind::kAdded) {
        ++added;
      } else {
        ++updated; // kRevived 也算一次更新：行还是那一行，只是复活了
      }
      ++done;
      lastFile = batch[i].file.relativePath;
    }
    txn.commit();
  }
  (void)rootId;

  std::lock_guard<std::mutex> lock(statusMutex_);
  status_.added += added;
  status_.updated += updated;
  status_.scanned += done;
  if (!lastFile.empty()) status_.currentFile = lastFile;
}

void Scanner::emitProgress() {
  ScanStatus snapshot = status();
  ctx_.events().emitThrottled("scan.progress", snapshot.scanId,
                              Json{{"scanId", snapshot.scanId},
                                   {"scanned", snapshot.scanned},
                                   {"total", snapshot.total},
                                   {"file", snapshot.currentFile}});
}

} // namespace yinxia::scan
