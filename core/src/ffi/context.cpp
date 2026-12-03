// CoreContext 的 out-of-line 实现：构造/析构必须放在能看到 db::Database 完整
// 定义的地方（见 yx/context.h 顶部的说明）。
#include "yx/context.h"

#include <chrono>
#include <filesystem>
#include <stdexcept>

#include "db/connection.h"
#include "db/migrations.h"
#include "db/repo_meta.h"
#include "db/track_identity.h"
#include "cover/cover_cache.h"
#include "download/download_manager.h"
#include "event_bus.h"
#include "scan/scanner.h"
#include "scan/remote_scan.h"
#include "transcode/job_manager.h"

namespace yinxia::core {

CoreContext::CoreContext()
    : events_(std::make_unique<EventBus>()),
      transcodeJobs_(std::make_unique<transcode::JobManager>(*this)),
      scanner_(std::make_unique<scan::Scanner>(*this)),
      remoteScan_(std::make_unique<scan::RemoteScan>(*this)) {}

CoreContext::~CoreContext() {
  // 显式写在最前面，不依赖成员析构顺序的记忆：三个后台线程组都必须先停，
  // 它们停下来之前 db_ / events_ 不能被销毁。
  //
  // 顺序照 §4.5 的关闭流程：先停扫描（它拿着写锁），再停转码，最后停下载
  // ——下载 worker 停下来时还要把正在跑的任务落成"停在第几字节"，那一步
  // 需要库还活着。
  scanner_.reset();
  transcodeJobs_.reset();
  downloads_.reset();
}

void CoreContext::setEventCallback(yx_event_fn fn, void* userData) {
  events_->setCallback(fn, userData);
}

void CoreContext::openDatabase() {
  if (db_) {
    throw std::runtime_error("db_error: database already opened");
  }
  if (paths.dbPath.empty()) {
    throw std::runtime_error("invalid_arg: dbPath is empty");
  }

  // ":memory:" 不是真实路径，不要去给它建目录。
  if (paths.dbPath != ":memory:") {
    std::filesystem::path file(paths.dbPath);
    if (file.has_parent_path()) {
      std::error_code ec;
      std::filesystem::create_directories(file.parent_path(), ec);
      if (ec) {
        throw std::runtime_error("io_error: cannot create data directory: " + ec.message());
      }
    }
  }

  db_ = std::make_unique<db::Database>(db::Database::open(paths.dbPath));
  db::migrate(*db_);
  db::backfillGroupKeys(*db_);

  // device_id 首次打开时生成并落库，之后每次打开读回同一个值。包在事务里是因为
  // db/ 层的约定是事务由调用方开——这里的"调用方"就是 openDatabase。
  {
    auto txn = db_->begin();
    deviceId_ = db::ensureDeviceId(*db_);
    txn.commit();
  }

  // 封面缓存跟库放在同一个数据目录下（§5.4 的目录布局）：两者生命周期一致，
  // 删库就该连缓存一起删。目录本身按需创建，这里只记下根路径。
  // dataDir 为空 = 调用方只给了 dbPath（测试里的 ":memory:"），没有地方放缓存，
  // 于是 covers() 保持 nullptr，扫描链路会跳过封面提取。
  if (!paths.dataDir.empty()) {
    covers_ = std::make_unique<cover::CoverCache>(std::filesystem::path(paths.dataDir) /
                                                  "covers");
  }

  // 下载队列要等库开好才有意义。makeCurlHttpClient() 在没有 vendor libcurl 的
  // 构建里返回 nullptr，那时队列照常受理增删改查，任务一开跑就以 unsupported
  // 失败（见 download_manager.h 构造函数的说明）。
  downloads_ = std::make_unique<download::DownloadManager>(*this,
                                                           download::makeCurlHttpClient());
  // §6.5：把上次被强杀时遗留的 running 改成 paused，并让还排着队的接着跑。
  downloads_->restore();
}

download::DownloadManager& CoreContext::downloads() {
  if (!downloads_) {
    throw std::runtime_error("db_error: database is not initialized");
  }
  return *downloads_;
}

int64_t CoreContext::nowMs() {
  using namespace std::chrono;
  return duration_cast<milliseconds>(system_clock::now().time_since_epoch()).count();
}

db::Database& CoreContext::db() {
  if (!db_) {
    throw std::runtime_error("db_error: database is not initialized");
  }
  return *db_;
}

} // namespace yinxia::core
