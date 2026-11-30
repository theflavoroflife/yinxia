#include "download/download_manager.h"

#include <algorithm>
#include <chrono>
#include <fstream>
#include <stdexcept>
#include <system_error>

#include "cover/cover_extractor.h"
#include "db/repo_roots.h"
#include "db/repo_tracks.h"
#include "download/download_task.h"
#include "ffi/event_bus.h"
#include "meta/tag_reader.h"
#include "meta/tag_writer.h"
#include "meta/track_builder.h"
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

} // namespace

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

std::string DownloadManager::enqueue(const db::DownloadRequest& request) {
  auto id = db::enqueue(ctx_.db(), request, nowMs());
  kick();
  return id;
}

bool DownloadManager::pause(std::string_view id) {
  {
    std::lock_guard<std::mutex> lock(mutex_);
    auto it = active_.find(std::string(id));
    if (it != active_.end()) {
      it->second->cancelling.store(false);
      it->second->stop.store(true);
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
  // done 不能 resume：要重下得重新 enqueue（那会复用同一行并清空进度）。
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
    auto it = active_.find(std::string(id));
    if (it != active_.end()) {
      it->second->cancelling.store(true);
      it->second->stop.store(true);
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
  return true;
}

bool DownloadManager::remove(std::string_view id) {
  auto row = db::getDownloadById(ctx_.db(), id);
  if (!row) return false;
  {
    std::lock_guard<std::mutex> lock(mutex_);
    auto it = active_.find(std::string(id));
    if (it != active_.end()) {
      // 正在下。先让它停下来，删库那一步交给 worker——现在就删会让 worker
      // 在收尾时 UPDATE 一行已经不存在的记录。
      it->second->cancelling.store(true);
      it->second->removeAfter.store(true);
      it->second->stop.store(true);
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
  // 正好把"没东西可删"和"删了 N 字节"分开。
  const int64_t size = static_cast<int64_t>(fs::file_size(file, ec));
  if (ec) return false;
  fs::remove(util::win32Extended(file), ec);
  if (ec) return false;
  bytesFreed += size;
  return true;
}

AlbumRemoval DownloadManager::removeAlbum(std::string_view artist, std::string_view album) {
  AlbumRemoval out;
  const auto rows = db::listDownloadsByAlbum(ctx_.db(), artist, album);

  bool tombstoned = false;
  fs::path albumDir; // 组内所有行落的是同一个 <根>/<艺术家>/<专辑>/ 目录
  for (const auto& row : rows) {
    {
      std::lock_guard<std::mutex> lock(mutex_);
      auto it = active_.find(row.id);
      if (it != active_.end()) {
        // 正在跑：置标志走 worker 收尾（removeFilesAfter 让 Done 分支连刚落地
        // 的文件一起删）。库里那行现在不动，理由同 remove()。
        it->second->cancelling.store(true);
        it->second->removeAfter.store(true);
        it->second->removeFilesAfter.store(true);
        it->second->stop.store(true);
        ++out.removed;
        continue;
      }
    }
    const fs::path dest = destinationFor(row);
    if (deleteFileIfPresent(dest, out.bytesFreed)) ++out.filesDeleted;
    fs::path sidecar = dest;
    sidecar += ".license.json"; // 追加不换扩展名，同 writeLicenseSidecar
    if (deleteFileIfPresent(sidecar, out.bytesFreed)) ++out.filesDeleted;
    if (deleteFileIfPresent(tempPathFor(row), out.bytesFreed)) ++out.filesDeleted;

    db::removeDownload(ctx_.db(), row.id);
    // 半截/失败的行也可能墓碑到库里那行——下载入库过又被重新入队的情况。
    // 查不着就是 no-op（softDeleteBySource 对没有匹配返回空表）。
    if (!db::softDeleteBySource(ctx_.db(), row.sourceId, row.remoteId, nowMs(),
                                ctx_.deviceId())
             .empty()) {
      tombstoned = true;
    }
    ++out.removed;
    albumDir = dest.parent_path();
  }

  // 清掉空目录（空才删：fs::remove 对非空目录报错，用户自己放进这个专辑
  // 目录里的文件就这么被保下来）。.yinxia-tmp 多数时候是空壳，先清它，
  // 专辑目录才有机会空出来。正在跑的任务收尾前它还非空——留待 worker 的
  // cleanupAfterRemove 再试一次。
  if (!albumDir.empty()) {
    std::error_code ec;
    fs::remove(util::win32Extended(albumDir / ".yinxia-tmp"), ec);
    fs::remove(util::win32Extended(albumDir), ec);
    fs::remove(util::win32Extended(albumDir.parent_path()), ec);
  }

  // 入库过的曲目被墓碑了：像下载入库那样通知一声（runOne 的 Done 分支同款），
  // 库页面（songs/albums/...）才会把这几行收走。
  if (tombstoned) {
    ctx_.events().emit("library.changed", "", Json{{"scope", "tracks"}});
  }
  return out;
}

void DownloadManager::cleanupAfterRemove(const db::DownloadRecord& record,
                                         const fs::path& file) {
  int64_t freed = 0;
  deleteFileIfPresent(file, freed);
  fs::path sidecar = file;
  sidecar += ".license.json";
  deleteFileIfPresent(sidecar, freed);

  bool tombstoned = false;
  {
    // worker 线程：db 要走锁序（先 dbMutex）。
    std::lock_guard<std::mutex> dbLock(ctx_.dbMutex());
    tombstoned = !db::softDeleteBySource(ctx_.db(), record.sourceId, record.remoteId,
                                         nowMs(), ctx_.deviceId())
                     .empty();
  }
  if (tombstoned) {
    ctx_.events().emit("library.changed", "", Json{{"scope", "tracks"}});
  }

  // 空才删的目录清理，同 removeAlbum 收尾那三下。
  std::error_code ec;
  fs::remove(util::win32Extended(file.parent_path() / ".yinxia-tmp"), ec);
  fs::remove(util::win32Extended(file.parent_path()), ec);
  fs::remove(util::win32Extended(file.parent_path().parent_path()), ec);
}

void DownloadManager::pauseAll() {
  {
    std::lock_guard<std::mutex> lock(mutex_);
    for (auto& [id, control] : active_) {
      control->cancelling.store(false);
      control->stop.store(true);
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
  // listDownloads 是 created_at DESC（"最近入队在前"），而队列该先进先出，
  // 所以整窗取出来倒着看。窗口开得够大，否则队列长过窗口时取到的会是"最近
  // 50 条里最老的那条"，而不是全局最老的那条。
  const auto queued = db::listDownloads(ctx_.db(), db::DownloadState::kQueued, 0, 10000);
  for (auto it = queued.rbegin(); it != queued.rend(); ++it) {
    if (active_.count(it->id) != 0) continue;
    db::setState(ctx_.db(), it->id, db::DownloadState::kRunning, std::nullopt, nowMs());
    control = std::make_shared<Active>();
    active_[it->id] = control;
    out = *it;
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

    runOne(record, control);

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

fs::path DownloadManager::rootDir() const {
  std::lock_guard<std::mutex> lock(mutex_);
  if (!settings_.dir.empty()) return settings_.dir;
  return fs::path(ctx_.paths.dataDir) / "downloads";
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
  if (!record.format.empty()) name += "." + record.format;
  return rootDir() / artist / album / name;
}

fs::path DownloadManager::tempPathFor(const db::DownloadRecord& record) const {
  return destinationFor(record).parent_path() / ".yinxia-tmp" / (record.id + ".part");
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
    out << sidecar.dump(2);
  } else {
    // 和标签写回一样不算下载失败：许可信息同时也在 `downloads` 表里，
    // sidecar 只是为了让文件离开本软件之后还带着出处。
    util::logWarn("download: 许可 sidecar 写不出来 " + path.string());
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
    util::logWarn("download: 标签写回失败 " + file.string() + ": " + written.errorMessage);
  }
}

std::string DownloadManager::importToLibrary(const db::DownloadRecord& record,
                                             const fs::path& file) {
  // 标签解析不碰库，放在锁外面做——一首歌几十毫秒，拿着 dbMutex 等它会把
  // 所有 yx_call 堵住。
  const auto tags = meta::readTags(file);

  std::lock_guard<std::mutex> dbLock(ctx_.dbMutex());
  const auto roots = db::listRoots(ctx_.db());
  const auto canonical = fs::weakly_canonical(file);

  for (const auto& root : roots) {
    const auto rootPath = fs::weakly_canonical(fs::path(root.path));
    auto rel = canonical.lexically_relative(rootPath);
    if (rel.empty() || rel.native().rfind(fs::path("..").native(), 0) == 0) continue;

    scan::FileEntry entry;
    entry.relativePath = rel.generic_string();
    std::error_code ec;
    entry.size = static_cast<int64_t>(fs::file_size(file, ec));
    entry.mtime = static_cast<int64_t>(
        std::chrono::duration_cast<std::chrono::seconds>(
            fs::last_write_time(file, ec).time_since_epoch())
            .count());

    auto built = meta::buildTrack(root.id, entry, tags);
    // 下载来的曲目带上来源，UI 才能在详情里显示"来自 Jamendo"并跳回原页面。
    built.input.sourceId = record.sourceId;
    built.input.remoteId = record.remoteId;

    auto tx = ctx_.db().begin();
    const auto trackId =
        db::upsertFromScan(ctx_.db(), built.input, nowMs(), ctx_.deviceId());
    tx.commit();
    return trackId;
  }
  // 下载目录没被加成音乐库根。不是错误：文件已经在盘上了，用户随时可以
  // 把那个目录加进来。
  return {};
}

void DownloadManager::runOne(const db::DownloadRecord& record,
                             const std::shared_ptr<Active>& control) {
  auto& events = ctx_.events();

  auto finish = [&](db::DownloadState state, const std::string& code,
                    const std::string& message) {
    std::lock_guard<std::mutex> dbLock(ctx_.dbMutex());
    if (control->removeAfter.load()) {
      db::removeDownload(ctx_.db(), record.id);
      return;
    }
    db::setState(ctx_.db(), record.id, state,
                 code.empty() ? std::nullopt : std::optional<std::string_view>(code), nowMs());
    (void)message;
  };

  if (http_ == nullptr) {
    finish(db::DownloadState::kFailed, "unsupported", {});
    events.emit("download.error", record.id,
                Json{{"id", record.id},
                     {"code", "unsupported"},
                     {"message", "这个构建没有网络能力（没有链接 libcurl）"}});
    return;
  }

  TaskSpec spec;
  spec.url = record.url;
  spec.finalPath = destinationFor(record);
  spec.tempPath = tempPathFor(record);
  spec.expectedTotal = record.bytesTotal.value_or(-1);
  {
    std::lock_guard<std::mutex> lock(mutex_);
    spec.maxBytesPerSecond = settings_.maxBytesPerSecond;
    spec.userAgent = settings_.userAgent;
  }

  int64_t total = spec.expectedTotal;
  auto lastDbWrite = std::chrono::steady_clock::now();
  auto lastSpeedAt = lastDbWrite;
  int64_t lastSpeedBytes = record.bytesDone;
  int64_t bps = 0;

  TaskHooks hooks;
  hooks.onTotal = [&](int64_t v) {
    total = v;
    std::lock_guard<std::mutex> dbLock(ctx_.dbMutex());
    db::updateProgress(ctx_.db(), record.id, record.bytesDone, v, nowMs());
  };
  hooks.onProgress = [&](int64_t bytesDone) {
    const auto now = std::chrono::steady_clock::now();
    if (now - lastSpeedAt >= kSpeedWindow) {
      const auto ms = std::chrono::duration_cast<std::chrono::milliseconds>(now - lastSpeedAt)
                          .count();
      if (ms > 0) bps = (bytesDone - lastSpeedBytes) * 1000 / ms;
      lastSpeedAt = now;
      lastSpeedBytes = bytesDone;
    }
    if (now - lastDbWrite >= kDbProgressInterval) {
      lastDbWrite = now;
      std::lock_guard<std::mutex> dbLock(ctx_.dbMutex());
      db::updateProgress(ctx_.db(), record.id, bytesDone, std::nullopt, nowMs());
    }
    events.emitThrottled("download.progress", record.id,
                         Json{{"id", record.id},
                              {"bytes", bytesDone},
                              {"total", total},
                              {"bps", bps}});
  };
  hooks.shouldStop = [&] { return control->stop.load(); };

  const TaskResult result = runTask(*http_, spec, hooks);

  // 不管结局如何，先把进度落库——暂停之后 UI 要显示"已下载 37%"。
  {
    std::lock_guard<std::mutex> dbLock(ctx_.dbMutex());
    db::updateProgress(ctx_.db(), record.id, result.bytesDone,
                       result.total >= 0 ? std::optional<int64_t>(result.total) : std::nullopt,
                       nowMs());
  }

  switch (result.outcome) {
    case TaskOutcome::Done: {
      writeLicenseSidecar(record, result.path);
      // 先写标签再入库：importToLibrary 读的就是文件里的标签。
      applyTags(record, result.path);
      std::string trackId = importToLibrary(record, result.path);
      {
        std::lock_guard<std::mutex> dbLock(ctx_.dbMutex());
        db::setFilePath(ctx_.db(), record.id, result.path.string(), nowMs());
      }
      finish(db::DownloadState::kDone, {}, {});
      events.emit("download.done", record.id,
                  Json{{"id", record.id},
                       {"state", "done"},
                       {"trackId", trackId},
                       {"path", result.path.string()}});
      if (!trackId.empty()) {
        events.emit("library.changed", "", Json{{"scope", "tracks"}});
      }
      // removeAlbum 赶在这之前把整组标成「连文件一起删」：文件刚刚落地，
      // 用户已经明确说了不要它。清完再发 library.changed（墓碑那条）。
      if (control->removeAfter.load() && control->removeFilesAfter.load()) {
        cleanupAfterRemove(record, result.path);
      }
      break;
    }
    case TaskOutcome::Stopped: {
      const bool cancelling = control->cancelling.load();
      if (cancelling) {
        std::error_code ec;
        fs::remove(spec.tempPath, ec);
      }
      finish(cancelling ? db::DownloadState::kCancelled : db::DownloadState::kPaused, {}, {});
      if (cancelling) {
        // 取消也是"这个任务不会再有事件了"，按 §4.3 的必发规则发一条收尾。
        // 暂停不发：它随时可能 resume，发一条 done 会让 UI 把这一行收起来。
        events.emit("download.done", record.id,
                    Json{{"id", record.id}, {"state", "cancelled"}, {"trackId", ""},
                         {"path", ""}});
      }
      break;
    }
    case TaskOutcome::Failed: {
      finish(db::DownloadState::kFailed, result.errorCode, result.errorMessage);
      util::logWarn("download: 任务失败 " + record.id + " [" + result.errorCode + "] " +
                    result.errorMessage + "（" + record.url + "）");
      events.emit("download.error", record.id,
                  Json{{"id", record.id},
                       {"code", result.errorCode},
                       {"message", result.errorMessage}});
      // removeAlbum 的整组删除：半截的 `.part` 也不要了（记录已由上面的
      // finish 顺 removeAfter 删掉）。普通的 remove() 不删它——暂停语义要留。
      if (control->removeAfter.load() && control->removeFilesAfter.load()) {
        std::error_code ec;
        fs::remove(spec.tempPath, ec);
      }
      break;
    }
  }
}

} // namespace yinxia::download
