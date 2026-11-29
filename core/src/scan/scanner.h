#pragma once
#include <atomic>
#include <cstdint>
#include <mutex>
#include <optional>
#include <string>
#include <thread>
#include <vector>

#include "meta/track_builder.h"
#include "scan/diff.h"
#include "yx/context.h"

namespace yinxia::scan {

class ParsePool;

// design.md §6.1 / §14.3：编排四段流水线，对外只有 start / cancel / status。
//
// 线程模型（§4.5 的补充）：
//   - start() 由 FFI handler 调用，此时 dispatch 已经持有 CoreContext::dbMutex，
//     所以 start() 内部**不再**去锁它（非递归 mutex，再锁就是死锁）；
//   - 真正的扫描跑在 Scanner 自己的后台线程上，walk/parse 全程不持锁，
//     只有每 200 条一次的 commit 事务和开头的 loadScanIndex 才去抢 dbMutex。
//     这样一次几万首的扫描不会把 UI 的查询请求堵死（WAL 下读也不会被写阻塞，
//     但我们现在只有一条连接，所以靠这把锁串行化）。
enum class ScanState {
  kIdle,       // 从没扫过
  kRunning,
  kDone,
  kCancelled,
  kFailed,
};

// 状态的字符串形式，FFI 层和 scan.done 事件共用同一套名字（idle/running/
// done/cancelled/failed），免得两边各写一份对照表再漂移。
const char* scanStateName(ScanState state);

struct ScanStatus {
  std::string scanId;
  ScanState state = ScanState::kIdle;
  // 已经 walk 出来的候选文件总数。多个 root 时随扫描推进而增长。
  int64_t total = 0;
  int64_t scanned = 0;   // 已处理（入库或确认未变）的文件数
  int64_t added = 0;
  int64_t updated = 0;
  int64_t removed = 0;
  int64_t unchanged = 0;
  int64_t skippedEncrypted = 0;
  int64_t needsMeta = 0;
  std::string currentFile;
  int64_t startedAt = 0;
  int64_t finishedAt = 0;
  std::string error; // state==kFailed 时的 "code: message"
};

class Scanner {
 public:
  explicit Scanner(core::CoreContext& ctx);
  ~Scanner();
  Scanner(const Scanner&) = delete;
  Scanner& operator=(const Scanner&) = delete;

  // 启动一次扫描，返回 scanId。rootIds 为空表示扫描全部 enabled 的 root。
  // 已经有任务在跑时抛 "busy: ..."；rootIds 里有不存在的 id 时抛 "not_found: ..."。
  // 调用方必须已持有 CoreContext::dbMutex（见上面的线程模型说明）。
  std::string start(const std::vector<std::string>& rootIds);

  // 取消当前任务。scanId 为空表示"不管是哪个，取消正在跑的那个"。
  // 返回是否真的取消了（没有任务在跑、或 scanId 对不上时返回 false）。
  // 只是置标志位，不等待线程结束——取消后的收尾由 scan.done 事件通知。
  bool cancel(std::string_view scanId);

  ScanStatus status() const;

  // 等待后台线程结束。yx_shutdown 的关闭顺序（§4.5）会用到；测试也靠它做同步。
  void wait();

  // 每个 commit 事务的行数（§6.1 "每 200 条一个事务"）。测试会调小它。
  void setBatchSize(int64_t size);

 private:
  struct RootTarget {
    std::string id;
    std::string path;
  };

  void run(std::string scanId, std::vector<RootTarget> targets);
  void scanRoot(const RootTarget& target, ParsePool& pool);
  void commitBatch(const std::string& rootId,
                   const std::vector<ChangedFile>& batch,
                   const std::vector<std::optional<meta::BuildResult>>& parsed);
  void emitProgress();
  bool cancelled() const { return cancelFlag_.load(); }

  core::CoreContext& ctx_;
  std::thread worker_;
  std::atomic<bool> cancelFlag_{false};
  mutable std::mutex statusMutex_;
  ScanStatus status_;
  int64_t batchSize_ = 200;
};

} // namespace yinxia::scan
