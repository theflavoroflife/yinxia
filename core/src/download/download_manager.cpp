#include "download/download_manager.h"

#include <algorithm>
#include <chrono>
#include <cwctype>
#include <fstream>
#include <stdexcept>
#include <system_error>

#include "cover/cover_extractor.h"
#include "db/repo_roots.h"
#include "db/repo_tracks.h"
#include "download/download_task.h"
#include "sync/apply.h"
#include "ffi/event_bus.h"
#include "meta/tag_reader.h"
#include "meta/tag_writer.h"
#include "meta/track_builder.h"
#include "scan/walker.h"
#include "util/fs_name.h"
#include "util/json.h"
#include "util/log.h"
#include "util/paths.h"

namespace fs = std::filesystem;
using namespace std::chrono_literals;

namespace yinxia::download {

namespace {

/// 进度写库的节流间隔。事件那一侧有 EventBus 的 250ms（§4.3），但写库是另一
/// 回事：每收到 16KB 就 UPDATE 一次，一首 50MB 的歌要写三千多次，而这个值
/// 唯一的用途是"关掉 App 再打开时从哪儿接着下"——差几秒完全无所谓。
constexpr auto kDbProgressInterval = 1000ms;

/// 速度的采样窗口。短于这个间隔就不重算，否则 bps 会在块边界上剧烈抖动。
constexpr auto kSpeedWindow = 500ms;

/// 封面单独下载时的字节上限。比 cover::kMaxCoverBytes（32MB）严得多：那个值是
/// "本地文件里的图最大能有多大"，而这里是要**额外**走一次网络。曲源 API 给的
/// 封面链接通常是几十 KB 的列表缩略图，真撞上一张 2MB 以上的，多半是链接指错了
/// 地方（整版海报、甚至一个网页），不值得为它多花流量。
constexpr int64_t kMaxFetchedCoverBytes = 2 * 1024 * 1024;

int64_t nowMs() { return core::CoreContext::nowMs(); }

fs::path savedPath(std::string_view path) {
  try {
    return util::pathFromUtf8(path);
  } catch (const fs::filesystem_error&) {
    // 旧 Windows 版本曾用系统代码页保存下载路径。
    return fs::path(path);
  }
}

fs::path partPath(const fs::path& destination, const std::string& id) {
  return destination.parent_path() / ".yinxia-tmp" / (id + ".part");
}

/// 删完文件后把 `<根>/<艺术家>/<专辑>/` 这一串空壳剪掉。**空才删**：
/// fs::remove 对非空目录报错，用户自己放进去的文件就这么被保下来。
/// `.yinxia-tmp` 多数时候是空壳，先清它，专辑目录才有机会空出来。
void pruneEmptyDirs(const fs::path& albumDir) {
  if (albumDir.empty()) return;
  std::error_code ec;
  fs::remove(util::win32Extended(albumDir / ".yinxia-tmp"), ec);
  fs::remove(util::win32Extended(albumDir), ec);
  fs::remove(util::win32Extended(albumDir.parent_path()), ec);
}

bool isSeparator(fs::path::value_type ch) {
  return ch == fs::path::preferred_separator
#ifdef _WIN32
         || ch == L'/'
#endif
      ;
}

/// [child] 在 [root] 之下（或就是它本身）时，返回它相对 [root] 的那一段（相等
/// 时是 `.`）；不在其下返回空。两个入参都要先规范化（weakly_canonical）。
///
/// 不用 lexically_relative：Windows 的路径不分大小写（`C:\Music` 和 `c:\music`
/// 是同一个目录），path 的比较却是逐码元的，而下载目录来自配置、库根来自目录
/// 选择器，两边的写法常常只差大小写——按字面比会把已经登记过的目录再登记
/// 一遍，下到里面的歌反而入不了库。
std::optional<fs::path> relativeUnder(const fs::path& root, const fs::path& child) {
  fs::path::string_type rootText = root.native();
  fs::path::string_type childText = child.native();
#ifdef _WIN32
  const auto lower = [](fs::path::string_type& text) {
    for (auto& ch : text) ch = static_cast<fs::path::value_type>(std::towlower(ch));
  };
  lower(rootText);
  lower(childText);
#endif
  if (childText == rootText) return fs::path(".");
  if (childText.size() <= rootText.size() ||
      childText.compare(0, rootText.size(), rootText) != 0) {
    return std::nullopt;
  }
  // 前缀之后必须紧跟一个分隔符：`/a/bc` 不在 `/a/b` 下面。库根自己是盘符根 /
  // 根目录（`C:\`、`/`）时前缀已经带着分隔符，不用再判。
  const bool rootIsDirItself = isSeparator(rootText.back());
  if (!rootIsDirItself && !isSeparator(childText[rootText.size()])) return std::nullopt;
  // 去掉开头那个分隔符：相对路径从第一个组件起，和扫描器拼出来的一样。
  size_t start = rootText.size();
  while (start < child.native().size() && isSeparator(child.native()[start])) ++start;
  return fs::path(child.native().substr(start));
}

/// 库根在库里存的那条路径（UTF-8，util::paths.h 的约定）→ 规范化之后的本机
/// 路径。规范化不了就按字面路径比。
///
/// error_code 版本：抛出来的 filesystem_error 在这里等于让一次已经落盘成功的
/// 下载变成失败。
fs::path resolvedRootPath(const std::string& rootPath) {
  const auto raw = util::pathFromUtf8(rootPath);
  std::error_code ec;
  auto canonical = fs::weakly_canonical(raw, ec);
  return ec ? raw.lexically_normal() : canonical;
}

} // namespace

bool isSafeFormat(std::string_view format) {
  if (format.empty() || format.size() > 10) return false;
  return std::all_of(format.begin(), format.end(), [](char c) {
    return (c >= '0' && c <= '9') || (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z');
  });
}

DownloadManager::DownloadManager(core::CoreContext& ctx, std::unique_ptr<HttpClient> http)
    : ctx_(ctx), http_(std::move(http)) {
  startWorkers();
}

DownloadManager::~DownloadManager() { stopWorkers(); }

void DownloadManager::startWorkers() {
  // 线程数固定开到上限，真正的并发度靠 claimLocked 里的 busy_ 闸门控制。
  //
  // 为什么不按 settings_.concurrency 开、改设置时重建线程池：重建要 join，
  // 而 configure() 是从 FFI handler 调进来的——那时 dbMutex 已经被 dispatch
  // 握在手里，被 join 的 worker 却正等着同一把锁写进度。那是个必然死锁。
  // 多开几条大部分时间阻塞在条件变量上的线程，比这便宜得多。
  workers_.reserve(static_cast<size_t>(kMaxConcurrency));
  for (int i = 0; i < kMaxConcurrency; ++i) workers_.emplace_back([this] { workerLoop(); });
}

void DownloadManager::stopWorkers() {
  {
    std::lock_guard<std::mutex> lock(mutex_);
    stopping_ = true;
    // 正在下的任务按"暂停"收尾：`.part` 留着，下次启动 restore() 会把它们
    // 从 running 改成 paused，用户点继续就接着下。
    for (auto& [id, control] : active_) control->stop.store(true);
  }
  wakeup_.notify_all();
  for (auto& t : workers_) {
    if (t.joinable()) t.join();
  }
  workers_.clear();
}

void DownloadManager::restore() {
  std::lock_guard<std::mutex> dbLock(ctx_.dbMutex());
  for (const auto& row : db::listDownloads(ctx_.db(), db::DownloadState::kRunning, 0, 1000)) {
    db::setState(ctx_.db(), row.id, db::DownloadState::kPaused, std::nullopt, nowMs());
  }
}

void DownloadManager::start() {
  {
    std::lock_guard<std::mutex> lock(mutex_);
    started_ = true;
    hasWork_ = true;
  }
  wakeup_.notify_all();
}

void DownloadManager::configure(const Settings& settings) {
  bool widened = false;
  {
    std::lock_guard<std::mutex> lock(mutex_);
    const int before = settings_.concurrency;
    settings_ = settings;
    settings_.concurrency = std::clamp(settings_.concurrency, kMinConcurrency, kMaxConcurrency);
    // 只有闸门**开大**才需要叫醒 worker。调小不打断已经在跑的任务，等它们
    // 自己结束，并发度自然收到新值。无条件 notify 看着无害，但那会让
    // "构造完就 configure 一下" 变成一次凭空的队列扫描——队列里要是正好有
    // 刚写进去的行，调用方会莫名其妙地发现任务已经开跑了。
    widened = settings_.concurrency > before;
  }
  if (widened) kick();
}

Settings DownloadManager::settings() const {
  std::lock_guard<std::mutex> lock(mutex_);
  return settings_;
}

void DownloadManager::setHttpClient(std::unique_ptr<HttpClient> http) {
  std::lock_guard<std::mutex> lock(mutex_);
  if (!active_.empty()) {
    throw std::logic_error("download: 不能在有任务在跑的时候换掉 HttpClient");
  }
  http_ = std::move(http);
}

std::shared_ptr<DownloadManager::Active> DownloadManager::liveLocked(const std::string& id) const {
  auto it = active_.find(id);
  if (it == active_.end() || it->second->finalized) return nullptr;
  return it->second;
}

std::string DownloadManager::enqueue(const db::DownloadRequest& request) {
  const auto before = db::findByRemote(ctx_.db(), request.sourceId, request.remoteId);
  auto id = db::enqueue(ctx_.db(), request, nowMs());

  // 复用了一行没下完的旧任务（done 的行 db::enqueue 原样返回，不在此列）。
  if (before && before->state != db::DownloadState::kDone) {
    const auto after = db::getDownloadById(ctx_.db(), id);
    // `.part` 是按旧 URL 下的半截：URL 换了还拿它续传，Range 会把新文件的
    // 后半截拼在旧文件的前半截上。落盘目录（艺术家/专辑）变了的话旧 `.part`
    // 就成了没人认领的垃圾。两种都得扔。
    const bool stalePart =
        before->url != request.url || (after && tempPathFor(*before) != tempPathFor(*after));
    std::shared_ptr<Active> live;
    {
      std::lock_guard<std::mutex> lock(mutex_);
      live = liveLocked(id);
      if (live) {
        // 正在跑（可能已经被暂停/取消/删除叫停，只是 worker 还没收尾）。
        // 这次入队要算数：撤掉删除标志，让 finish() 收尾时改回 queued。
        live->removeAfter = false;
        live->removeFilesAfter = false;
        live->requeue = true;
        if (stalePart) {
          // 手上这份是旧 URL 的：停下、扔掉 `.part`，重新排队从头下。
          live->cancelling = true;
          live->discardPartial = true;
          live->stop.store(true);
        } else {
          // 同一个源：已经叫停的就留着 `.part`，重新排队时接着下。
          live->cancelling = false;
        }
      }
    }
    if (!live && stalePart) {
      std::error_code ec;
      fs::remove(util::win32Extended(tempPathFor(*before)), ec);
      if (before->filePath) {
        AlbumRemoval discarded;
        deletePublishedFile(savedPath(*before->filePath), discarded);
        db::setFilePath(ctx_.db(), id, std::nullopt, nowMs());
      }
    }
    if (live) {
      // worker 仍负责本次传输或清理，等它写完收尾状态才真正重新排队。
      db::setState(ctx_.db(), id, db::DownloadState::kRunning, std::nullopt, nowMs());
    }
  }
  kick();
  return id;
}

bool DownloadManager::pause(std::string_view id) {
  {
    std::lock_guard<std::mutex> lock(mutex_);
    if (auto live = liveLocked(std::string(id))) {
      live->cancelling = false;
      live->requeue = false;
      live->stop.store(true);
      return true;
    }
  }
  auto row = db::getDownloadById(ctx_.db(), id);
  if (!row) return false;
  if (row->state != db::DownloadState::kQueued) return false;
  db::setState(ctx_.db(), id, db::DownloadState::kPaused, std::nullopt, nowMs());
  return true;
}

bool DownloadManager::resume(std::string_view id) {
  auto row = db::getDownloadById(ctx_.db(), id);
  if (!row) return false;
  // done 不能 resume：已完成的记录仍代表这份成品。
  // queued / running 本来就在跑，resume 它们是空操作而不是错误。
  if (row->state == db::DownloadState::kDone) return false;
  if (row->state == db::DownloadState::kQueued || row->state == db::DownloadState::kRunning) {
    return false;
  }
  db::setState(ctx_.db(), id, db::DownloadState::kQueued, std::nullopt, nowMs());
  kick();
  return true;
}

bool DownloadManager::cancel(std::string_view id) {
  {
    std::lock_guard<std::mutex> lock(mutex_);
    if (auto live = liveLocked(std::string(id))) {
      live->cancelling = true;
      live->stop.store(true);
      live->requeue = false;
      return true;
    }
  }
  auto row = db::getDownloadById(ctx_.db(), id);
  if (!row) return false;
  if (row->state == db::DownloadState::kDone || row->state == db::DownloadState::kCancelled) {
    return false;
  }
  db::setState(ctx_.db(), id, db::DownloadState::kCancelled, std::nullopt, nowMs());
  std::error_code ec;
  fs::remove(util::win32Extended(tempPathFor(*row)), ec);
  if (row->filePath) {
    AlbumRemoval discarded;
    deletePublishedFile(savedPath(*row->filePath), discarded);
    db::setFilePath(ctx_.db(), id, std::nullopt, nowMs());
  }
  db::updateProgress(ctx_.db(), id, 0, std::nullopt, nowMs());
  return true;
}

bool DownloadManager::remove(std::string_view id) {
  auto row = db::getDownloadById(ctx_.db(), id);
  if (!row) return false;
  {
    std::lock_guard<std::mutex> lock(mutex_);
    if (auto live = liveLocked(std::string(id))) {
      // 正在下。先让它停下来，删库那一步交给 worker——现在就删会让 worker
      // 在收尾时 UPDATE 一行已经不存在的记录。
      live->cancelling = true;
      live->removeAfter = true;
      live->requeue = false;
      live->stop.store(true);
      return true;
    }
  }
  std::error_code ec;
  fs::remove(util::win32Extended(tempPathFor(*row)), ec);
  db::removeDownload(ctx_.db(), id);
  return true;
}

bool DownloadManager::deleteFileIfPresent(const fs::path& file, int64_t& bytesFreed) {
  std::error_code ec;
  // 先 stat 再删：删完就没法报"释放了多少"了。file_size 对不存在的路径报错，
  // 正好把"没东西可删"和"删了 N 字节"分开。stat 也得走长路径形式，否则
  // 超 260 的路径在这里就被当成"不存在"，文件根本删不着。
  const int64_t size = static_cast<int64_t>(fs::file_size(util::win32Extended(file), ec));
  if (ec) return false;
  if (!fs::remove(util::win32Extended(file), ec) || ec) return false;
  bytesFreed += size;
  return true;
}

void DownloadManager::deletePublishedFile(const fs::path& file, AlbumRemoval& removal) {
  if (deleteFileIfPresent(file, removal.bytesFreed)) ++removal.filesDeleted;
  fs::path sidecar = file;
  sidecar += ".license.json";
  if (deleteFileIfPresent(sidecar, removal.bytesFreed)) ++removal.filesDeleted;
}

AlbumRemoval DownloadManager::removeAlbum(std::string_view artist, std::string_view album) {
  AlbumRemoval out;
  const auto rows = db::listDownloadsByAlbum(ctx_.db(), artist, album);

  bool tombstoned = false;
  std::vector<fs::path> dirs; // 删完要试着剪掉的专辑目录
  // 删行 + 墓碑（tracks 是同步表，墓碑带 change_log）一个事务落：中途抛了
  // 就整组回滚，不会留下"行删了一半、墓碑打了一半"。文件删了回不来，所以
  // 文件放在每行的库操作之前——库回滚了，最坏是重下一遍。
  auto tx = ctx_.db().begin();
  for (const auto& row : rows) {
    {
      std::lock_guard<std::mutex> lock(mutex_);
      if (auto live = liveLocked(row.id)) {
        // 正在跑：置标志走 worker 收尾（removeFilesAfter 让 Done 分支连刚落地
        // 的文件一起删）。库里那行现在不动，理由同 remove()。
        live->cancelling = true;
        live->removeAfter = true;
        live->removeFilesAfter = true;
        live->requeue = false;
        live->stop.store(true);
        ++out.removed;
        continue;
      }
    }
    // file_path 在改名完成后登记。按规则重算可能指到用户的同名文件。
    if (row.filePath) {
      const auto file = savedPath(*row.filePath);
      deletePublishedFile(file, out);
      dirs.push_back(file.parent_path());
    }
    // `.part` 的名字带任务 id，不会撞上别人的文件，按规则算就是它。
    const fs::path part = tempPathFor(row);
    if (deleteFileIfPresent(part, out.bytesFreed)) ++out.filesDeleted;
    dirs.push_back(part.parent_path().parent_path());

    db::removeDownload(ctx_.db(), row.id);
    // 半截/失败的行也可能墓碑到库里那行——下载入库过又被重新入队的情况。
    // 查不着就是 no-op（softDeleteBySource 对没有匹配返回空表）。
    if (!db::softDeleteBySource(ctx_.db(), row.sourceId, row.remoteId, nowMs(),
                                ctx_.deviceId())
             .empty()) {
      tombstoned = true;
    }
    ++out.removed;
  }
  tx.commit();

  // 正在跑的任务收尾前目录还非空——留待 worker 的 cleanupAfterRemove 再试。
  for (const auto& dir : dirs) pruneEmptyDirs(dir);

  // 入库过的曲目被墓碑了：像下载入库那样通知一声（runOne 的 Done 分支同款），
  // 库页面（songs/albums/...）才会把这几行收走。
  if (tombstoned) {
    ctx_.events().emit("library.changed", "", Json{{"scope", "tracks"}});
  }
  return out;
}

void DownloadManager::pauseAll() {
  {
    std::lock_guard<std::mutex> lock(mutex_);
    for (auto& [id, control] : active_) {
      // 退出只为仍在下载的任务请求暂停，保留已提交的取消和删除意图。
      if (!control->stop.exchange(true)) control->cancelling = false;
    }
  }
  for (const auto& row : db::listDownloads(ctx_.db(), db::DownloadState::kQueued, 0, 1000)) {
    db::setState(ctx_.db(), row.id, db::DownloadState::kPaused, std::nullopt, nowMs());
  }
}

std::vector<db::DownloadRecord> DownloadManager::list(std::optional<db::DownloadState> state,
                                                      int64_t offset, int64_t limit) {
  return db::listDownloads(ctx_.db(), state, offset, limit);
}

void DownloadManager::wait() {
  for (;;) {
    {
      std::lock_guard<std::mutex> dbLock(ctx_.dbMutex());
      std::lock_guard<std::mutex> lock(mutex_);
      // 没 start 过就没人会去领队列，这时候"队列里还有货"不是在忙，
      // 否则这里会永远转下去。
      const bool queueIdle =
          !started_ || db::listDownloads(ctx_.db(), db::DownloadState::kQueued, 0, 1).empty();
      if (busy_ == 0 && queueIdle) return;
    }
    std::unique_lock<std::mutex> lock(mutex_);
    idle_.wait_for(lock, 10ms);
  }
}

void DownloadManager::kick() {
  {
    std::lock_guard<std::mutex> lock(mutex_);
    // start() 之前不放队列：那时核心还不知道该往哪个目录落盘，跑起来的任务
    // 会落进默认的 `<dataDir>/downloads`。入队本身照常成功，列表里看得见。
    if (!started_) return;
    hasWork_ = true;
  }
  wakeup_.notify_all();
}

bool DownloadManager::claimLocked(db::DownloadRecord& out, std::shared_ptr<Active>& control) {
  if (busy_ >= settings_.concurrency) return false; // 并发闸门（§6.5 的 1–6）
  // 重排的任务可能还在 active_ 等 worker 摘除，所以额外取这些槽位。
  const auto queued = db::listOldestQueued(ctx_.db(), static_cast<int64_t>(active_.size()) + 1);
  for (const auto& candidate : queued) {
    if (active_.count(candidate.id) != 0) continue;
    db::setState(ctx_.db(), candidate.id, db::DownloadState::kRunning, std::nullopt, nowMs());
    control = std::make_shared<Active>();
    active_[candidate.id] = control;
    out = candidate;
    out.state = db::DownloadState::kRunning;
    return true;
  }
  return false;
}

void DownloadManager::workerLoop() {
  for (;;) {
    {
      std::unique_lock<std::mutex> lock(mutex_);
      wakeup_.wait(lock, [&] { return stopping_ || hasWork_; });
      if (stopping_) return;
    }

    db::DownloadRecord record;
    std::shared_ptr<Active> control;
    bool got = false;
    {
      // 锁序是全局统一的 dbMutex → mutex_（dispatch.cpp 在调 handler 之前
      // 就拿着 dbMutex，handler 再调到这里来拿 mutex_）。反过来会死锁。
      std::lock_guard<std::mutex> dbLock(ctx_.dbMutex());
      std::lock_guard<std::mutex> lock(mutex_);
      if (stopping_) return;
      got = claimLocked(record, control);
      if (got) {
        ++busy_;
      } else {
        hasWork_ = false;
      }
    }
    if (!got) {
      idle_.notify_all();
      continue;
    }

    try {
      runOne(record, control);
    } catch (const std::exception& e) {
      failUnexpectedly(record, control, e.what());
    } catch (...) {
      failUnexpectedly(record, control, "未知异常");
    }

    {
      std::lock_guard<std::mutex> lock(mutex_);
      active_.erase(record.id);
      --busy_;
      hasWork_ = true; // 后面可能还排着，让大家再去看一眼
    }
    wakeup_.notify_all();
    idle_.notify_all();
  }
}

void DownloadManager::failUnexpectedly(const db::DownloadRecord& record,
                                       const std::shared_ptr<Active>& control,
                                       const std::string& what) {
  // 库写不进去（SQLITE_FULL / 库被锁）、文件系统抛了之类。任务不能就这么
  // 卡在 running：能写库就落 failed，写不了也只能记日志——这里再抛出去就是
  // worker 线程上的 std::terminate，整个 App 跟着没了。
  try {
    util::logError("download: 任务异常终止 " + record.id + "：" + what);
  } catch (...) {
  }
  try {
    std::lock_guard<std::mutex> dbLock(ctx_.dbMutex());
    if (control->finalized) return;
    if (control->stop.load()) {
      try {
        const auto row = db::getDownloadById(ctx_.db(), record.id);
        TaskResult stopped;
        if (row) stopped.bytesDone = row->bytesDone;
        const auto file = row && row->filePath ? savedPath(*row->filePath) : fs::path();
        if (finishStopped(record, *control, tempPathFor(record), file, stopped)) return;
      } catch (...) {
        if (control->finalized) return;
        // 仍试着标记失败，保留库里已经登记的落点供重试。
      }
    }
    if (control->removeAfter && !control->removeFilesAfter) {
      db::removeDownload(ctx_.db(), record.id);
    } else {
      db::setState(ctx_.db(), record.id, db::DownloadState::kFailed,
                   std::optional<std::string_view>("internal"), nowMs());
    }
    control->finalized = true;
  } catch (...) {
  }
  try {
    ctx_.events().emit("download.error", record.id,
                       Json{{"id", record.id},
                            {"code", "internal"},
                            {"message", "下载过程中出了意外错误，详见日志"}});
  } catch (...) {
  }
}

fs::path DownloadManager::rootDir() const {
  std::lock_guard<std::mutex> lock(mutex_);
  if (!settings_.dir.empty()) return settings_.dir;
  return util::pathFromUtf8(ctx_.paths.dataDir) / "downloads";
}

fs::path DownloadManager::destinationFor(const db::DownloadRecord& record) const {
  const std::string artist =
      util::sanitizeComponent(record.artist.empty() ? "未知艺术家" : record.artist);
  const std::string album =
      util::sanitizeComponent(record.album.empty() ? "未知专辑" : record.album);
  // §6.5 写的是 `<NN> - <Title>`，但 downloads 表里没有音轨号——曲源 API
  // 给的元数据里本来也常常没有。等 schema 补上 track_no 再加前缀；现在按
  // 标题命名，重名由 util::uniquePath 兜底。
  std::string name = util::sanitizeComponent(record.title.empty() ? record.remoteId
                                                                  : record.title);
  // 不合规的 format（FFI 入口已经拒了，这里防的是库里的旧行）宁可不要扩展名。
  if (isSafeFormat(record.format)) name += "." + record.format;
  return rootDir() / util::pathFromUtf8(artist) / util::pathFromUtf8(album) /
      util::pathFromUtf8(name);
}

fs::path DownloadManager::tempPathFor(const db::DownloadRecord& record) const {
  return partPath(destinationFor(record), record.id);
}

void DownloadManager::writeLicenseSidecar(const db::DownloadRecord& record,
                                          const fs::path& file) const {
  if (!record.license && !record.pageUrl) return; // 没有许可信息就不写空壳
  Json sidecar{
      {"title", record.title},
      {"artist", record.artist},
      {"album", record.album},
      {"sourceId", record.sourceId},
      {"remoteId", record.remoteId},
      {"url", record.url},
      {"license", record.license ? Json(*record.license) : Json(nullptr)},
      {"pageUrl", record.pageUrl ? Json(*record.pageUrl) : Json(nullptr)},
      {"downloadedAt", nowMs()},
  };
  // 文件名是 `<完整文件名>.license.json`，不是把扩展名换掉——`a.mp3` 和
  // `a.flac` 同目录共存时换扩展名会让两者共用一个 sidecar。
  fs::path path = file;
  path += ".license.json";
  std::ofstream out(util::win32Extended(path), std::ios::binary);
  if (out) {
    out << dumpJson(sidecar, 2);
  } else {
    // 和标签写回一样不算下载失败：许可信息同时也在 `downloads` 表里，
    // sidecar 只是为了让文件离开本软件之后还带着出处。
    util::logWarn("download: 许可 sidecar 写不出来 " + util::pathToUtf8(path));
  }
}

std::string DownloadManager::fetchCover(const std::string& url) {
  if (http_ == nullptr || url.empty()) return {};

  HttpRequest request;
  request.url = url;
  {
    std::lock_guard<std::mutex> lock(mutex_);
    // 限速同样适用：封面是和歌曲走同一条网络的，不该绕过用户设的上限。
    request.maxBytesPerSecond = settings_.maxBytesPerSecond;
    request.userAgent = settings_.userAgent;
  }

  std::string bytes;
  bool tooBig = false;
  HttpSink sink;
  sink.onHeaders = [&](const HttpHeaders& headers) {
    if (headers.status != 200) return false;
    if (headers.contentLength > kMaxFetchedCoverBytes) {
      tooBig = true;
      return false;
    }
    if (headers.contentLength > 0) bytes.reserve(static_cast<size_t>(headers.contentLength));
    return true;
  };
  sink.onData = [&](const char* data, size_t n) {
    // 服务端没给 Content-Length（chunked）时只能边收边数。
    if (static_cast<int64_t>(bytes.size() + n) > kMaxFetchedCoverBytes) {
      tooBig = true;
      return false;
    }
    bytes.append(data, n);
    return true;
  };

  const HttpResult result = http_->fetch(request, sink);
  if (tooBig || !result.ok()) return {};
  // 扩展名和声明的 Content-Type 都可能撒谎，魔数不会：认不出来的八成是一页
  // HTML 错误页，塞进 APIC 里只会让播放器显示一个破图标。
  if (!cover::sniffImageFormat(bytes)) return {};
  return bytes;
}

void DownloadManager::applyTags(const db::DownloadRecord& record, const fs::path& file) {
  meta::TagEdit edit;
  // 空字符串在 TagEdit 里是"把这一项删掉"的意思，而曲源没给某个字段只应该是
  // "不动"，所以空值一律不往里放。
  if (!record.title.empty()) edit.title = record.title;
  if (!record.artist.empty()) edit.artist = record.artist;
  if (!record.album.empty()) edit.album = record.album;

  if (record.coverUrl) {
    // 文件里已经有内嵌封面时根本不用去下：writeTags 在 overwriteExisting
    // 为 false 时会原样留着它，白跑一次 HTTP。
    if (!cover::extractEmbedded(file)) {
      edit.coverBytes = fetchCover(*record.coverUrl);
      if (!edit.coverBytes.empty()) {
        edit.coverMime = cover::mimeFor(*cover::sniffImageFormat(edit.coverBytes));
      }
    }
  }

  // overwriteExisting 保持默认的 false：服务器上那个文件的标签是上传者写的，
  // 通常比 API 的摘要字段更细（作曲、录音年份、音轨号），只在它什么都没有时
  // 才轮到曲源元数据补位。
  //
  // 写不进去（只读、被杀毒软件占用、容器不支持）**不算下载失败**：文件本身
  // 仍然是完整的，音乐照样能听，入库那一步也照走——把它升级成一次下载失败，
  // 用户只会重下一遍再失败一次。所以这里只记一条 warn 就过去了。
  const auto written = meta::writeTags(file, edit);
  if (!written.ok() && written.outcome != meta::WriteOutcome::Unsupported) {
    util::logWarn("download: 标签写回失败 " + util::pathToUtf8(file) + ": " + written.errorMessage);
  }
}

std::optional<db::RootRecord> DownloadManager::ensureLibraryRoot(bool* added) {
  if (added) *added = false;
  const fs::path dir = rootDir();
  // 目录还不存在就不登记（理由见头文件）。顺带也就挡住了「下载目录改过之后
  // 补做的旧任务」：它的文件在旧位置，把新目录登记进来对这一首没有帮助。
  std::error_code ec;
  if (!fs::is_directory(util::win32Extended(dir), ec)) return std::nullopt;

  // error_code 版本：抛出来的 filesystem_error 在这里等于让一次已经落盘成功
  // 的下载变成失败。规范化不了就按字面路径比。
  std::error_code canonEc;
  auto canonical = fs::weakly_canonical(dir, canonEc);
  if (canonEc) canonical = dir.lexically_normal();

  for (const auto& root : db::listRoots(ctx_.db())) {
    // 远程根的 path 是服务器上的路径，和本机目录比不出上下级。
    if (root.kind != "local") continue;
    if (relativeUnder(resolvedRootPath(root.path), canonical)) return root;
  }

  // 登记规范化之后的写法：和上面比路径的口径一致，设置页里看到的也是一个
  // 确实存在的绝对路径（短文件名、符号链接都解开了）。
  const auto id = db::addRoot(ctx_.db(), util::pathToUtf8(canonical), nowMs());
  if (added) *added = true;
  return db::getRootById(ctx_.db(), id);
}

std::string DownloadManager::importToLibrary(const db::DownloadRecord& record,
                                             const fs::path& file,
                                             const std::optional<meta::RawTags>& tags,
                                             bool* rootAdded) {
  // 下载目录不在任何音乐目录之下时先把它登记成库根，不然这一首下完了也进
  // 不了曲库（见 ensureLibraryRoot）。
  ensureLibraryRoot(rootAdded);

  const auto roots = db::listRoots(ctx_.db());
  std::error_code canonEc;
  auto canonical = fs::weakly_canonical(file, canonEc);
  if (canonEc) canonical = file.lexically_normal();

  for (const auto& root : roots) {
    if (root.kind != "local") continue;
    const auto rel = relativeUnder(resolvedRootPath(root.path), canonical);
    if (!rel) continue;

    scan::FileEntry entry;
    entry.relativePath = rel->generic_string();
    std::error_code ec;
    const auto size = fs::file_size(util::win32Extended(file), ec);
    entry.size = ec ? 0 : static_cast<int64_t>(size);
    // 和扫描器同一个口径（unix 秒）。file_time_type 的纪元不是 unix 纪元，
    // 直接取 time_since_epoch 的话下一次扫描必然判成"改过了"重新解析。
    std::error_code timeEc;
    const auto mtime = fs::last_write_time(util::win32Extended(file), timeEc);
    entry.mtime = timeEc ? 0 : scan::toUnixSeconds(mtime);

    auto built = meta::buildTrack(root.id, entry, tags);
    // 下载来的曲目带上来源，UI 才能在详情里显示"来自 Jamendo"并跳回原页面。
    built.input.sourceId = record.sourceId;
    built.input.remoteId = record.remoteId;

    return db::upsertFromScan(ctx_.db(), built.input, nowMs(), ctx_.deviceId());
  }
  // 走到这里说明文件不在当前下载目录里，也不在任何库根之下——下载目录改过
  // 之后补做的旧任务（record.filePath 还是旧位置）。不是错误：文件已经在
  // 盘上了，用户随时可以把那个目录加进来。
  return {};
}

void DownloadManager::runOne(const db::DownloadRecord& record,
                             const std::shared_ptr<Active>& control) {
  auto& events = ctx_.events();

  TaskSpec spec;
  spec.url = record.url;
  spec.finalPath = destinationFor(record);
  spec.tempPath = partPath(spec.finalPath, record.id);
  spec.expectedTotal = record.bytesTotal.value_or(-1);
  {
    std::lock_guard<std::mutex> lock(mutex_);
    spec.maxBytesPerSecond = settings_.maxBytesPerSecond;
    spec.userAgent = settings_.userAgent;
  }
  // L2 的鉴权头（迁移 004 的 headers 列，JSON 对象）。坏 JSON 当没带——服务器
  // 会回 401，按状态码报，比在这儿猜一个错强。
  if (record.headers) {
    Json headers = Json::parse(*record.headers, nullptr, false);
    if (headers.is_object()) {
      for (auto it = headers.begin(); it != headers.end(); ++it) {
        if (it.value().is_string()) spec.extraHeaders.emplace_back(it.key(), it.value().get<std::string>());
      }
    }
  }

  // 已落盘但尚未入库的任务直接从实际路径收尾，例如上次写库失败。
  if (record.filePath) {
    const auto file = savedPath(*record.filePath);
    std::error_code ec;
    if (fs::is_regular_file(util::win32Extended(file), ec)) {
      TaskResult landed;
      landed.outcome = TaskOutcome::Done;
      landed.path = file;
      landed.bytesDone = record.bytesDone;
      landed.total = record.bytesTotal.value_or(-1);
      finishAttempt(record, control, spec.tempPath, landed);
      return;
    }
    if (ec && ec != std::errc::no_such_file_or_directory) {
      throw fs::filesystem_error("download: 无法访问已下载的文件", file, ec);
    }
    std::lock_guard<std::mutex> dbLock(ctx_.dbMutex());
    db::setFilePath(ctx_.db(), record.id, std::nullopt, nowMs());
  }

  if (http_ == nullptr) {
    TaskResult unavailable;
    unavailable.errorCode = "unsupported";
    unavailable.errorMessage = "这个构建没有网络能力（没有链接 libcurl）";
    finishAttempt(record, control, spec.tempPath, unavailable);
    return;
  }

  int64_t total = spec.expectedTotal;
  auto lastDbWrite = std::chrono::steady_clock::now();
  auto lastSpeedAt = lastDbWrite;
  int64_t lastSpeedBytes = record.bytesDone;
  int64_t bps = 0;

  // 这两个钩子是从 HTTP 实现的回调里调进来的——libcurl 的 C 栈帧上抛 C++
  // 异常是未定义行为。进度落库是锦上添花（收尾那次 updateProgress 才是准的），
  // 写不进去记一笔就过。
  TaskHooks hooks;
  hooks.onTotal = [&](int64_t v) {
    total = v;
    try {
      std::lock_guard<std::mutex> dbLock(ctx_.dbMutex());
      if (!control->discardPartial) {
        db::updateProgress(ctx_.db(), record.id, record.bytesDone, v, nowMs());
      }
    } catch (const std::exception& e) {
      util::logWarn(std::string("download: 总长写库失败 ") + e.what());
    }
  };
  hooks.onProgress = [&](int64_t bytesDone) {
    try {
      const auto now = std::chrono::steady_clock::now();
      if (now - lastSpeedAt >= kSpeedWindow) {
        const auto ms =
            std::chrono::duration_cast<std::chrono::milliseconds>(now - lastSpeedAt).count();
        if (ms > 0) bps = (bytesDone - lastSpeedBytes) * 1000 / ms;
        lastSpeedAt = now;
        lastSpeedBytes = bytesDone;
      }
      if (now - lastDbWrite >= kDbProgressInterval) {
        lastDbWrite = now;
        std::lock_guard<std::mutex> dbLock(ctx_.dbMutex());
        if (!control->discardPartial) {
          db::updateProgress(ctx_.db(), record.id, bytesDone, std::nullopt, nowMs());
        }
      }
      events.emitThrottled("download.progress", record.id,
                           Json{{"id", record.id},
                                {"bytes", bytesDone},
                                {"total", total},
                                {"bps", bps}});
    } catch (const std::exception& e) {
      util::logWarn(std::string("download: 进度写库失败 ") + e.what());
    }
  };
  hooks.shouldStop = [&] { return control->stop.load(); };

  finishAttempt(record, control, spec.tempPath, runTask(*http_, spec, hooks));
}

bool DownloadManager::finishStopped(const db::DownloadRecord& record, Active& control,
                                    const fs::path& part, const fs::path& file,
                                    const TaskResult& result) {
  if (!control.stop.load()) return false;
  const bool remove = control.removeAfter;
  const bool removeFiles = control.removeFilesAfter;
  // 普通「清记录」保留已完成的文件，并走正常入库。整组删除则不发布它。
  if (remove && !removeFiles && !file.empty()) return false;

  const bool cancelling = control.cancelling;
  const bool discard = cancelling || remove || control.discardPartial;
  const bool requeue = control.requeue && !remove;
  const auto state = requeue ? db::DownloadState::kQueued
                             : cancelling ? db::DownloadState::kCancelled
                                          : db::DownloadState::kPaused;
  auto& db = ctx_.db();
  auto tx = db.begin();
  if (discard) {
    std::error_code ec;
    fs::remove(util::win32Extended(part), ec);
    if (!file.empty()) {
      AlbumRemoval discarded;
      deletePublishedFile(file, discarded);
      if (!remove) db::setFilePath(db, record.id, std::nullopt, nowMs());
    }
  }

  bool libraryChanged = false;
  if (remove) {
    if (removeFiles) {
      libraryChanged = !db::softDeleteBySource(db, record.sourceId, record.remoteId,
                                             nowMs(), ctx_.deviceId()).empty();
    }
    db::removeDownload(db, record.id);
  } else {
    db::updateProgress(db, record.id, discard ? 0 : result.bytesDone, std::nullopt, nowMs());
    db::setState(db, record.id, state, std::nullopt, nowMs());
  }
  tx.commit();
  control.finalized = true;

  if (remove && removeFiles) {
    pruneEmptyDirs(part.parent_path().parent_path());
    if (!file.empty() && file.parent_path() != part.parent_path().parent_path()) {
      pruneEmptyDirs(file.parent_path());
    }
  }
  if (libraryChanged) {
    ctx_.events().emit("library.changed", "", Json{{"scope", "tracks"}});
  }
  if (cancelling && !requeue) {
    ctx_.events().emit("download.done", record.id,
                      Json{{"id", record.id}, {"state", "cancelled"}, {"trackId", ""},
                           {"path", ""}});
  }
  return true;
}

void DownloadManager::finishAttempt(const db::DownloadRecord& record,
                                    const std::shared_ptr<Active>& control,
                                    const fs::path& part, const TaskResult& result) {
  auto& db = ctx_.db();
  auto& events = ctx_.events();
  if (result.outcome != TaskOutcome::Done) {
    {
      std::lock_guard<std::mutex> lock(ctx_.dbMutex());
      if (finishStopped(record, *control, part, {}, result)) return;

      const bool requeue = control->requeue;
      auto tx = db.begin();
      db::updateProgress(db, record.id, result.bytesDone,
                         result.total >= 0 ? std::optional<int64_t>(result.total) : std::nullopt,
                         nowMs());
      db::setState(db, record.id,
                   requeue ? db::DownloadState::kQueued : db::DownloadState::kFailed,
                   requeue ? std::nullopt : std::optional<std::string_view>(result.errorCode),
                   nowMs());
      tx.commit();
      control->finalized = true;
      if (requeue) return;
    }
    util::logWarn("download: 任务失败 " + record.id + " [" + result.errorCode + "] " +
                  result.errorMessage);
    events.emit("download.error", record.id,
                Json{{"id", record.id}, {"code", result.errorCode},
                     {"message", result.errorMessage}});
    return;
  }

  const auto& file = result.path;
  const auto path = util::pathToUtf8(file);
  {
    std::lock_guard<std::mutex> lock(ctx_.dbMutex());
    if (control->stop.load() &&
        (control->cancelling || control->discardPartial) &&
        finishStopped(record, *control, part, file, result)) return;
    try {
      // 登记真正的落点（可能带重名后缀）。此后标签或入库失败时可续做收尾。
      auto tx = db.begin();
      db::setFilePath(db, record.id, path, nowMs());
      db::updateProgress(db, record.id, result.bytesDone,
                         result.total >= 0 ? std::optional<int64_t>(result.total) : std::nullopt,
                         nowMs());
      tx.commit();
    } catch (...) {
      // 旧落点已在库里；新文件没登记成功时尽量搬回 .part，避免下一次下出副本。
      if (!record.filePath || *record.filePath != path) {
        std::error_code ec;
        fs::rename(util::win32Extended(file), util::win32Extended(part), ec);
        if (ec) util::logWarn("download: 无法恢复暂存文件 " + path + "：" + ec.message());
      }
      throw;
    }
    if (finishStopped(record, *control, part, file, result)) return;
  }

  // L2 保留服务器文件原样。普通曲源先写标签，入库以文件的实际标签为准。
  if (record.kind != db::kDownloadKindL2) {
    writeLicenseSidecar(record, file);
    applyTags(record, file);
  }
  const auto tags = meta::readTags(file);
  std::string trackId;
  bool rootAdded = false;
  {
    std::lock_guard<std::mutex> lock(ctx_.dbMutex());
    if (finishStopped(record, *control, part, file, result)) return;
    // 曲库和下载终态一起提交；失败时只保留已登记文件，下次继续做入库。
    auto tx = db.begin();
    trackId = importToLibrary(record, file, tags, &rootAdded);
    if (control->removeAfter) {
      db::removeDownload(db, record.id);
    } else {
      db::setState(db, record.id, db::DownloadState::kDone, std::nullopt, nowMs());
    }
    tx.commit();
    control->finalized = true;
    if (!trackId.empty()) {
      try {
        sync::retryPending(db);
      } catch (const std::exception& e) {
        util::logWarn(std::string("download: 同步挂起项稍后重试：") + e.what());
      }
    }
  }

  if (rootAdded) {
    // 多了一个音乐目录：设置页的目录清单和监视文件夹的清单都跟着刷新。
    events.emit("library.changed", "", Json{{"scope", "roots"}});
  }
  events.emit("download.done", record.id,
              Json{{"id", record.id}, {"state", "done"}, {"trackId", trackId}, {"path", path}});
  if (!trackId.empty()) {
    events.emit("library.changed", "", Json{{"scope", "tracks"}});
  }
}

} // namespace yinxia::download
