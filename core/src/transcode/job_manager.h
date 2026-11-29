// §4.2 的 `transcode.start` / `transcode.cancel` / `transcode.list` 背后的队列。
//
// **为什么不是监管 `yinxia-convert` 子进程**（design.md §6.6 原来是那么写的）：
// 转码实现已经整个在 `core/src/transcode/` 里了，`yinxia-convert` 只是它的一层
// 进程外壳（§14.7）。核心自己再去起那个外壳，等于把结构化的事件 dump 成
// NDJSON 文本、跨管道传一遍、再解析回来，中间还要解决"找不找得到那个 exe"
// 这个部署问题——安装包少拷一个文件、或者用户单独拿走 DLL，功能就没了。
// 直接在进程内调 `transcode::run()` 省掉这一整圈，代价是转码崩溃会带走 App；
// 但真正会崩的是 ffmpeg，而它**无论哪条路都是独立子进程**（§14.7
// `process.h`），核心这边只是读它的退出码。
//
// 命令行那一半因此保持不变：`yinxia-convert` 仍然是能单独拷走用的工具
// （transcode.md §2 的全部契约由它负责），只是 App 不再经过它。
//
// 线程模型：一个后台 worker 串行跑队列里的任务。**不并发跑多个任务**——
// `--jobs` 已经在单个任务内部并行了，再叠一层只会让 N 个 ffmpeg 抢同一块盘，
// 总时间不降反升，而且进度条会变成一堆互相穿插的百分比。
#pragma once

#include <atomic>
#include <condition_variable>
#include <cstdint>
#include <memory>
#include <mutex>
#include <optional>
#include <string>
#include <thread>
#include <vector>

#include "transcode/job_runner.h"
#include "transcode/options.h"
#include "yx/context.h"

namespace yinxia::transcode {

enum class JobState {
  Queued,    // 在队列里等前面的任务
  Running,
  Done,      // 正常收尾。有文件失败也算 Done，看 failed 计数（§6.6：退出码 1 不算任务失败）
  Cancelled,
  Failed,    // 整个任务没跑起来：输入路径不存在、找不到 ffmpeg
};

const char* jobStateName(JobState s);

/// 单个文件的失败，攒起来给 §6.6 的"错误汇总"用。
struct JobError {
  std::string file;
  std::string code; // transcode.md §3 的固定错误码
  std::string message;
};

/// 一个任务的对外快照。`transcode.list` 直接按这些字段序列化。
struct JobInfo {
  std::string jobId;
  JobState state = JobState::Queued;

  // 参数回显，和 NDJSON 的 job 事件同义：UI 列表里要显示"转成什么"。
  std::string format;
  std::string quality;
  std::string preset; // 空 = 没用预设
  std::string outDir;

  int total = 0;
  int done = 0;
  int skipped = 0;
  int failed = 0;
  std::string currentFile;

  int64_t createdAt = 0;
  int64_t startedAt = 0;  // 0 = 还在排队
  int64_t finishedAt = 0;

  /// 整个任务级别的失败原因（state == Failed 时非空），形如 "input_error: ..."。
  std::string error;

  /// 单文件错误，最多留 kMaxErrors 条；真实总数看 [failed]。
  std::vector<JobError> errors;
};

/// 一个任务最多留多少条单文件错误。整目录全军覆没时（盘满、路径没权限）
/// 错误条数等于文件数，全塞进一次 `transcode.list` 的返回里会让那条 JSON
/// 有几 MB，而用户看前几条就明白了。
inline constexpr size_t kMaxErrors = 100;

class JobManager {
 public:
  explicit JobManager(core::CoreContext& ctx);
  ~JobManager();
  JobManager(const JobManager&) = delete;
  JobManager& operator=(const JobManager&) = delete;

  /// 入队一个任务，返回 jobId。立即返回，不等它跑完。
  /// options.inputs 为空时抛 "invalid_arg: ..."。
  std::string start(const Options& options);

  /// 取消。jobId 为空 = 取消正在跑的那个。排队中的任务直接变成 Cancelled；
  /// 正在跑的那个只是置标志位，已经开工的文件会跑完（见 RunHooks::cancelled）。
  /// 返回是否真的取消了什么。
  bool cancel(std::string_view jobId);

  /// 全部任务，按创建顺序。已完成的任务会保留一段时间供 UI 回看。
  std::vector<JobInfo> list() const;

  /// 某一个任务。找不到返回 nullopt。
  std::optional<JobInfo> get(std::string_view jobId) const;

  /// 等队列跑空。yx_shutdown 的关闭顺序要用；测试靠它做同步。
  void wait();

 private:
  struct Job {
    JobInfo info;
    Options options;
    std::atomic<bool> cancelFlag{false};
  };

  void workerLoop();
  void runOne(const std::shared_ptr<Job>& job);
  void pruneFinished(); // 调用方必须持有 mutex_

  core::CoreContext& ctx_;
  mutable std::mutex mutex_;
  std::condition_variable wakeup_;   // 有新任务 / 要收摊
  std::condition_variable idle_;     // 队列跑空了，wait() 等这个
  std::vector<std::shared_ptr<Job>> jobs_;
  bool stopping_ = false;
  bool busy_ = false;
  std::thread worker_;
};

/// 已完成任务的保留条数。超出后从最老的开始丢——UI 要的是"刚才那几次转换"，
/// 不是一份完整的历史账本（真要的话应该落库，而不是攒在内存里）。
inline constexpr size_t kMaxFinishedJobs = 50;

} // namespace yinxia::transcode
