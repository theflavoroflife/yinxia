// design.md §6.5 的队列那一半：持久化、并发槽位、暂停/恢复/取消、落盘后入库。
//
// 和 transcode::JobManager 的区别在"队列住在哪儿"：转码任务是内存里的，App
// 一关就没了（重开一次转换对话框重新点一下即可）；下载队列**必须落库**——
// 一张无损专辑下到一半关掉 App，重开之后要能接着下，这正是 §6.5 "启动时恢复
// running → paused" 那一条的来历。所以这里的真相在 `downloads` 表里，内存中
// 只存"哪几个正在跑、它们的停止标志"。
//
// 线程模型（§4.5 的 download ×3）：N 个 worker 各自跑一个任务。HTTP 本身是
// 阻塞的，所以线程数就是并发数。
//
// **锁序：先 ctx.dbMutex()，再本类的 mutex_。** 这不是本类自己挑的——
// `ffi/dispatch.cpp` 在调用任何 handler 之前就已经握着 dbMutex，而 handler
// 会调到下面这些公开方法里来拿 mutex_，所以顺序是被 FFI 层定死的，worker
// 线程只能照办（见 claimLocked 的注释）。两条推论：
//
//   1. 下面所有公开方法都**假定调用方已经持有 ctx.dbMutex()**，自己不再去拿
//      ——它们直接 ctx.db()。从 FFI 之外调（比如测试）必须自己先锁上。
//      唯一的例外是 restore() 和 wait()，它们自己拿锁，调用方不能持有。
//   2. 真正下载的那段（runOne）**两把锁都不持有**：几十兆的传输要是攥着
//      dbMutex，整个 yx_call 就全堵死了。它只在写进度时短暂地拿一下。
#pragma once

#include <atomic>
#include <condition_variable>
#include <cstdint>
#include <filesystem>
#include <memory>
#include <mutex>
#include <optional>
#include <set>
#include <string>
#include <thread>
#include <unordered_map>
#include <vector>

#include "db/repo_downloads.h"
#include "db/repo_roots.h"
#include "download/http_client.h"
#include "download/download_task.h"
#include "meta/tag_reader.h"
#include "yx/context.h"

namespace yinxia::download {

/// §8.2 `download.*` 里和核心有关的那几项。配置文件本身在 Dart 侧
/// （§8.2），核心只接受被告知的结果。
struct Settings {
  /// 落盘根目录。§6.5 的 `Music/Yinxia`，由 App 按平台算好传进来。
  /// 空 = `<dataDir>/downloads`，保证没配置过也能用。
  std::filesystem::path dir;

  /// 并发槽位，1–6。改这个值只挪动闸门：已经在跑的任务不会被打断，
  /// 调小之后等它们各自结束，并发度自然收到新值。
  int concurrency = 3;

  /// 单任务限速，字节/秒。0 = 不限。
  int64_t maxBytesPerSecond = 0;

  std::string userAgent;
};

/// 并发槽位的上下限（§6.5 "并发默认 3（设置可调 1–6）"）。
inline constexpr int kMinConcurrency = 1;
inline constexpr int kMaxConcurrency = 6;

/// `format` 能不能当扩展名拼进落盘文件名：1–10 位 ASCII 字母数字（mp3、
/// flac、mp31……）。它来自曲源 API，是远端数据——带着 `../` 拼进路径就能
/// 把文件写到下载目录外面去。FFI 入口拿它拒参，destinationFor 拿它兜底。
bool isSafeFormat(std::string_view format);

/// removeAlbum（§7.2 下载页「按专辑删除」）的结果。removed 计的是删掉
/// （或交给 worker 收尾时删掉）的任务记录数；filesDeleted / bytesFreed 只计
/// **实际删掉**的文件——被占用的、本来就不在的都不算，UI 好如实报数。
struct AlbumRemoval {
  int64_t removed = 0;
  int64_t filesDeleted = 0;
  int64_t bytesFreed = 0;
};

class DownloadManager {
 public:
  /// [http] 为 nullptr 表示这个构建没有 HTTP 能力（没 vendor libcurl，
  /// §16.6 的降级构建）。那时队列照常受理入队和增删改查，但每个任务一开跑
  /// 就以 `unsupported` 失败——比让 `download.enqueue` 直接报错好：UI 的
  /// 下载列表仍然看得见这首歌和失败原因，而不是一个没有上下文的弹窗。
  DownloadManager(core::CoreContext& ctx, std::unique_ptr<HttpClient> http);
  ~DownloadManager();
  DownloadManager(const DownloadManager&) = delete;
  DownloadManager& operator=(const DownloadManager&) = delete;

  /// 启动时的恢复（§6.5）：把库里遗留的 `running` 全部改成 `paused`。
  /// 上次是被强杀的，那些任务没有线程在跑，留着 running 会让 UI 永远转圈。
  /// **不**自动续传——要不要接着下是用户的决定。由 openDatabase() 调。
  void restore();

  /// 让队列跑起来，并记住"已经可以跑了"。
  ///
  /// 和 restore() 分开、而且**不在 openDatabase() 里调**，是因为落盘目录是
  /// App 在启动后通过 configure() 告诉核心的：在那之前把队列放出去，文件会
  /// 落到默认的 `<dataDir>/downloads` 而不是用户设的 `Music/Yinxia`。
  /// 所以 `download.configure` 这个方法在应用完设置之后才调它。
  ///
  /// 在此之前 enqueue() / resume() 照常受理，只是不会有 worker 去领——这正是
  /// 想要的：任务在列表里排着，等 App 把设置交上来再一起开始。
  void start();

  void configure(const Settings& settings);
  Settings settings() const;

  /// 换掉传输层。**只给测试用**：真实构建里 HTTP 实现在构造时就定下了。
  /// 必须在任何任务开跑之前调——有任务在跑时调会抛 std::logic_error，
  /// 因为 worker 正拿着旧的那个在收数据。
  void setHttpClient(std::unique_ptr<HttpClient> http);

  /// 入队。重复入队同一首（sourceId+remoteId）的语义见 repo_downloads::enqueue。
  /// 旧行没下完时：URL 或落盘目录变了，旧 `.part` 删掉（那是另一份内容，
  /// 拿来续传会拼出坏文件）；旧行正在跑，则让它收尾后重新排队而不是落终态。
  std::string enqueue(const db::DownloadRequest& request);

  /// 暂停。正在跑的任务会停在当前字节数上，`.part` 留着。
  /// 返回 false = 这个 id 不存在，或者它已经处于不能暂停的状态（done/failed）。
  bool pause(std::string_view id);

  /// 重新排队。paused / failed / cancelled 都能 resume；done 保留成品。
  bool resume(std::string_view id);

  /// 取消。和暂停的区别是**`.part` 会被删掉**——取消意味着不打算再下了。
  bool cancel(std::string_view id);

  /// 删除任务记录。正在跑的会先取消。已经下好的文件不删（§6.5 的
  /// repo_downloads::removeDownload 注释：清任务和删歌是两件事）。
  bool remove(std::string_view id);

  /// §7.2 下载页「按专辑删除」：把 (artist, album) 分组的任务**连同落盘
  /// 文件**一起清掉——和 remove() 的区别就在"删不删歌"上，那个是清记录，
  /// 这个是真删文件。文件包括成品、`.license.json` sidecar 和半截的
  /// `.part`；入库过的曲目按 (sourceId, remoteId) 打墓碑（repo_tracks::
  /// softDeleteBySource），并像下载入库时那样发一条 `library.changed`。
  ///
  /// 成品只认 **file_path**（已改名后登记的真实落点），绝不按落盘规则
  /// 重算：uniquePath 可能给它加过 " (2)"，下载目录也可能改过，重算出来的
  /// 那个名字可能正是用户自己的文件、或 remove() 时说好要保留的旧文件。
  /// 未登记落点的行只有 `.part` 可删。
  ///
  /// 匹配键是 downloads 表里的**原始字符串**（空串 = 未知艺术家/未知专辑
  /// 那一组），UI 的分组键是同一份。没有匹配返回全 0，不是错误。
  ///
  /// 正在跑的任务先置停止标志，文件删除交给 worker 收尾（removeFilesAfter
  /// 标志）——理由同 remove()：现在就删库那一步，worker 会在收尾时 UPDATE
  /// 一行已经不存在的记录；文件更是可能还没落盘。文件刚落地时也会删除，
  /// 并跳过入库。分组目录在清完之后**空才删**（fs::remove 对非空目录
  /// 失败，正好不会碰用户自己放进 <根>/<艺术家>/<专辑>/ 里的文件）。
  ///
  /// 同锁序约定：调用方（dispatch）已持有 ctx.dbMutex()。
  AlbumRemoval removeAlbum(std::string_view artist, std::string_view album);

  /// 下载目录所在的库根；下载目录在盘上、却不在任何一个本地库根之下时，把它
  /// 自己登记成库根（FR-3.1「下载完成即入库」，design.md §18.8 落地注）。返回
  /// 那一行库根。
  ///
  /// 为什么不让用户自己加：手机上的下载目录是应用私有目录，系统的目录选择器
  /// 根本够不着；Windows 上音乐目录不包含下载目录时也一样入库不了，只是用户
  /// 能绕过去。核心自己登记，两端的行为就是同一种。
  ///
  /// 目录还不存在时**不登记**、返回空：`download.configure` 在启动最前面调，
  /// 新装机时目录还没建出来，登记一个不存在的目录只会让之后每次扫描都以
  /// 失败收场——等第一首歌下完、目录真的有了，入库那一步再登记。
  /// [added] 非空时写回这次有没有新登记一行（找到了已有的库根是 false）。
  ///
  /// 同锁序约定：调用方（dispatch / runOne）已持有 ctx.dbMutex()。新登记的
  /// 那一行和调用方事务里的其余写入同进同退。
  std::optional<db::RootRecord> ensureLibraryRoot(bool* added = nullptr);

  /// 全部暂停。`yx_shutdown` 的关闭顺序要用（§4.5）。
  void pauseAll();

  std::vector<db::DownloadRecord> list(std::optional<db::DownloadState> state,
                                       int64_t offset, int64_t limit);

  /// 等到没有任务在跑且队列里没有 queued 的。测试靠它做同步；
  /// 生产代码不该调用——下载是用户控制的长任务，等它结束没有意义。
  void wait();

 private:
  /// 一个正在跑的任务的控制块。worker 持有 shared_ptr，所以即使任务刚好
  /// 在 cancel 之后结束、从 active_ 里摘掉了，worker 那边的引用仍然有效。
  struct Active {
    // HTTP 回调和析构线程只看/改 stop。其余字段整体受 dbMutex 保护。
    std::atomic<bool> stop{false};
    /// true = 取消（删 `.part`），false = 暂停（留着）。
    bool cancelling = false;
    /// 结束之后把这行记录也删掉（remove 落在正在跑的任务上时置位）。
    bool removeAfter = false;
    /// removeAfter 之外**连文件一起删**（removeAlbum 落在正在跑的任务上时
    /// 置位）。remove() 不置它——那是"清记录"，文件保留；两个标志分开，
    /// 同一个收尾路径才伺候得动两种语义。
    bool removeFilesAfter = false;
    /// 收尾时别落终态、改回 queued 再排一次（enqueue 落在正在跑的同一首上时
    /// 置位：用户又点了一次下载，不能让 worker 收尾时把这次入队覆盖掉）。
    /// 同一份内容传完时直接收尾，任务已停止时按请求重新排队。
    bool requeue = false;
    /// 旧请求的内容已被替换。接下来的暂停或继续也不能把旧内容接回去。
    bool discardPartial = false;
    /// 收尾已写进库。之后任务虽然还在
    /// active_ 里（workerLoop 收尾时才摘），但不会再碰库里这一行，标志置了
    /// 也没人看——公开方法见到它要按"不在跑"处理，见 liveLocked()。
    bool finalized = false;
  };

  /// active_ 里**还没收尾**的任务；不在或已 finalized 返回 nullptr。
  /// 调用方持有 dbMutex 和 mutex_（finalized 是在 dbMutex 里置的，持有
  /// dbMutex 时它不会在判断之后才变）。
  std::shared_ptr<Active> liveLocked(const std::string& id) const;

  /// runOne 抛出来的异常的兜底：任务记 failed/`internal`、发 download.error。
  /// worker 线程上的异常没人接就是 std::terminate。
  void failUnexpectedly(const db::DownloadRecord& record, const std::shared_ptr<Active>& control,
                        const std::string& what);

  void startWorkers();
  void stopWorkers();
  void workerLoop();

  /// 叫醒 worker 去看一眼队列。start() 之前是空操作。
  void kick();

  /// 从库里领一个 queued 任务并把它置成 running。领到了返回 true。
  /// **调用方必须同时持有 ctx_.dbMutex() 和 mutex_，并且是按这个顺序拿的。**
  /// 这是全局唯一的锁序：dispatch.cpp 在调 handler 之前就握着 dbMutex，
  /// handler 再调到本类的公开方法里拿 mutex_，所以 worker 也只能这么拿。
  bool claimLocked(db::DownloadRecord& out, std::shared_ptr<Active>& control);

  void runOne(const db::DownloadRecord& record, const std::shared_ptr<Active>& control);
  void finishAttempt(const db::DownloadRecord& record, const std::shared_ptr<Active>& control,
                     const std::filesystem::path& part, const TaskResult& result);
  /// 调用方持有 dbMutex。处理已请求的暂停、取消、删除或重排，返回是否已收尾。
  bool finishStopped(const db::DownloadRecord& record, Active& control,
                     const std::filesystem::path& part, const std::filesystem::path& file,
                     const TaskResult& result);

  /// §6.5 的落盘路径规则。
  std::filesystem::path rootDir() const;
  std::filesystem::path destinationFor(const db::DownloadRecord& record) const;
  std::filesystem::path tempPathFor(const db::DownloadRecord& record) const;

  /// 删一个文件（存在才删，stat 于删除之前）。返回删没删掉；删掉把大小
  /// 累进 [bytesFreed]。拿不到大小（不在盘上）或删不动（被占用——Windows
  /// 共享冲突）都当没删：清理是 best-effort，别为一个被占用的文件把整个
  /// removeAlbum 打成失败。路径必须经 win32Extended 再交给 fs::remove
  /// （§14.8），这里统一包掉。
  bool deleteFileIfPresent(const std::filesystem::path& file, int64_t& bytesFreed);

  void deletePublishedFile(const std::filesystem::path& file, AlbumRemoval& removal);

  /// 把曲源给的元数据写回文件（§6.5 "完成后：TagLib 写入完整标签 + 内嵌封面"）。
  ///
  /// 必须在 importToLibrary **之前**调：入库读的就是文件里的标签，顺序反了
  /// 库里存的还是服务器那份。失败不影响下载结果，理由见实现里的注释。
  void applyTags(const db::DownloadRecord& record, const std::filesystem::path& file);

  /// 取 `coverUrl` 指向的图片字节。拿不到（没网络能力、HTTP 失败、太大、
  /// 认不出是图片）一律返回空串：封面是锦上添花，为它把一次成功的下载判成
  /// 失败没有道理。
  std::string fetchCover(const std::string& url);

  /// 把下好的文件并入音乐库（§6.5 "下载即入库"）。返回 track id；
  /// 文件不在任何一个已知根目录下时先把下载目录登记成库根（见
  /// ensureLibraryRoot，[rootAdded] 写回这次有没有登记）。仍然返回空串的
  /// 只剩一种情况：文件落在既不是当前下载目录、也不在任何库根之下的地方
  /// （下载目录改过之后补做的旧任务），那不是错误。调用方持有 dbMutex 并已
  /// 开启事务。
  std::string importToLibrary(const db::DownloadRecord& record,
                              const std::filesystem::path& file,
                              const std::optional<meta::RawTags>& tags,
                              bool* rootAdded = nullptr);

  /// 写 `<文件名>.license.json`（§6.5）。没有许可信息就不写。
  void writeLicenseSidecar(const db::DownloadRecord& record,
                           const std::filesystem::path& file) const;

  core::CoreContext& ctx_;
  std::unique_ptr<HttpClient> http_;

  mutable std::mutex mutex_;
  std::condition_variable wakeup_; // 有新任务 / 要收摊
  std::condition_variable idle_;   // wait() 等这个
  Settings settings_;
  std::vector<std::thread> workers_;
  std::unordered_map<std::string, std::shared_ptr<Active>> active_;
  bool stopping_ = false;
  /// start() 调过没有。见 start() 的说明。
  bool started_ = false;
  /// "值得去库里看一眼"。worker 不可能在只持有 mutex_ 的情况下查队列
  /// （锁序不允许），所以用这个标志代替"队列非空"：入队 / 恢复 / 某个任务
  /// 跑完都置位，查下来发现真没有了再清掉。
  bool hasWork_ = false;
  int busy_ = 0;
};

} // namespace yinxia::download
