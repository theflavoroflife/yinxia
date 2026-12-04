#pragma once
#include <array>
#include <cstdint>
#include <memory>
#include <mutex>
#include <string>

#include "yx/ffi.h"

namespace yinxia::db {
class Database;
}

namespace yinxia::scan {
class RemoteScan;
class Scanner;
}

namespace yinxia::cover {
class CoverCache;
}

namespace yinxia::transcode {
class JobManager;
}

namespace yinxia::download {
class DownloadManager;
}

namespace yinxia::core {

class EventBus;

struct Paths {
  std::string dataDir;
  // sqlite 文件路径。yx_init 默认取 <dataDir>/yinxia.db；测试可以通过
  // paths_json 里的 "dbPath" 显式覆盖（包括传 ":memory:"）。
  std::string dbPath;
};

// design.md §14.1：持有一次 yx_init 的全部可变状态。
// 目前是路径配置 + 唯一一条 sqlite 连接；线程池、EventBus 等随对应模块落地逐步
// 补充进来，但这个类的"核心生命周期容器"定位不要变——所有模块通过它拿到自己
// 需要的资源，不允许互相持有对方的全局单例。
//
// 这里刻意只前向声明 db::Database：context.h 属于对外公开的 core/include/yx/，
// 让它去 include core/src/db/connection.h 会把内部实现路径泄露给所有使用方。
// 代价是构造/析构必须是 out-of-line 的（unique_ptr 析构需要完整类型），写在
// core/src/ffi/context.cpp 里。
class CoreContext {
 public:
  CoreContext();
  ~CoreContext();
  CoreContext(const CoreContext&) = delete;
  CoreContext& operator=(const CoreContext&) = delete;

  Paths paths;

  // 打开（必要时连同父目录一起创建）paths.dbPath 处的库，并跑完 migration。
  // 重复调用是逻辑错误，抛 std::runtime_error。
  void openDatabase();

  bool hasDatabase() const { return db_ != nullptr; }

  // 还没 openDatabase 就取连接会抛 runtime_error，前缀 "db_error:" 让
  // ffi_api.cpp 的 extractErrorCode 能解析成 §4.4 错误码表里的 db_error。
  db::Database& db();

  // 本机设备 id（meta 表的 device_id，首次打开库时生成）。所有写操作都要带上
  // 它写进 change_log，所以缓存在 context 上，避免每个 handler 都去查一次 meta。
  const std::string& deviceId() const { return deviceId_; }
  // sync.rotateDeviceId 之后把缓存换成新值（design.md §19.10.5）。
  void setDeviceId(std::string_view deviceId) { deviceId_ = deviceId; }

  // 投递箱同步的密钥（design.md §19.10.3 / §19.10.8）：只放内存，不落盘。每次启动
  // 由 Dart 从系统凭证存储取出密钥、sync.key.set 交进来；没交进来之前所有
  // sync.mailbox.* 都报 invalid_arg。库 id 另外写进 meta（sync_library_id），设置页
  // 据此知道本机属于哪个库。
  bool hasSyncKey() const { return hasSyncKey_; }
  const std::array<unsigned char, 32>& syncKey() const { return syncKey_; }
  const std::string& syncLibraryId() const { return syncLibraryId_; }
  const std::string& appVersion() const { return appVersion_; }
  void setSyncKey(const std::array<unsigned char, 32>& key,
                  std::string_view libraryId,
                  std::string_view appVersion) {
    syncKey_ = key;
    hasSyncKey_ = true;
    syncLibraryId_ = libraryId;
    appVersion_ = appVersion;
  }
  void clearSyncKey() {
    hasSyncKey_ = false;
    syncKey_.fill(0);
  }

  // 统一的"现在"：Unix 毫秒。db/ 层的所有写函数都要求调用方传 now，这样单测
  // 能喂固定时间戳；真实调用链上的那个"调用方"就是 handler，它从这里取。
  // 做成虚拟函数之外的可替换点不在当前范围内——需要的时候再加注入。
  static int64_t nowMs();

  // 事件出口（§4.3）。yx_init 把 on_event/user_data 交给它，后台任务通过它
  // 往 Dart 侧发进度。没设回调时 emit 是空操作，所以核心内部可以无条件调用。
  EventBus& events() { return *events_; }
  void setEventCallback(yx_event_fn fn, void* userData);

  // §4.5 的线程模型里写事务是串行的。db-writer / db-reader 线程池还没落地，
  // 但 yx_call 本身已经可能被多个 isolate 调到，所以锁先建在 context 上，
  // 由 dispatch 在调用 handler 前统一加——等连接池落地后再细化成读写分离。
  std::mutex& dbMutex() { return dbMutex_; }

  // 扫描任务的宿主（§6.1）。全局唯一，一次只允许一个扫描在跑——并发扫同一个
  // 库只会让两个线程抢同一把写锁，没有收益。
  scan::Scanner& scanner() { return *scanner_; }
  scan::RemoteScan& remoteScan() { return *remoteScan_; }

  // 转码任务队列（§6.6 / §9.1 的 transcode.*）。和 scanner 一样挂在 context 上，
  // 但它完全不碰数据库——转码只读写文件系统，所以它的后台线程从不去抢 dbMutex。
  transcode::JobManager& transcodeJobs() { return *transcodeJobs_; }

  // 封面缓存（§6.2 / §14.5），根目录 <dataDir>/covers，在 openDatabase() 里建好。
  // paths.dataDir 为空时（测试里只给 dbPath=":memory:" 的那种用法）**返回 nullptr**：
  // 没有数据目录就没地方放缓存文件，扫描照常跑，只是不提取封面、不写 cover_id。
  // 所以每个调用方都必须判空。
  cover::CoverCache* covers() { return covers_.get(); }

  // 下载队列（§6.5 / §14.6）。和 scanner / transcodeJobs 不同，它在
  // openDatabase() 里才建出来——队列的真相在 `downloads` 表里，没有库就没有
  // 队列可言。openDatabase() 之前调会抛 db_error。
  download::DownloadManager& downloads();

 private:
  std::unique_ptr<db::Database> db_;
  std::unique_ptr<EventBus> events_;
  std::string deviceId_;
  std::array<unsigned char, 32> syncKey_{};
  bool hasSyncKey_ = false;
  std::string syncLibraryId_;
  std::string appVersion_;
  std::mutex dbMutex_;
  std::unique_ptr<cover::CoverCache> covers_;
  // 下面三个的析构都会 join 自己的后台线程，所以必须排在它们用到的资源
  // （db_ / events_ / covers_）后面——成员按声明逆序析构，放在最后才能保证
  // 线程先停下来。scanner_ 的线程可能正拿着 db_ / dbMutex_ / covers_ 在干活；
  // downloads_ 的 worker 同样要写 db_ 和 events_；transcodeJobs_ 的线程只用
  // events_，但同样不能让 events_ 先没。
  std::unique_ptr<transcode::JobManager> transcodeJobs_;
  std::unique_ptr<download::DownloadManager> downloads_;
  std::unique_ptr<scan::Scanner> scanner_;
  std::unique_ptr<scan::RemoteScan> remoteScan_;
};

} // namespace yinxia::core
