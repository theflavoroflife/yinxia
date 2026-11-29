#include "transcode/job_manager.h"

#include <algorithm>
#include <ostream>
#include <sstream>
#include <stdexcept>
#include <streambuf>

#include "ffi/event_bus.h"
#include "util/json.h"
#include "util/uuidv7.h"

namespace yinxia::transcode {
namespace {

/// 一个什么都不接的流。进程内调用不需要 `run()` 那两路文本输出：事件走
/// RunHooks::onEvent，诊断信息进 JobInfo::error。用 ostringstream 接着再扔掉
/// 也行，但一次整目录转换的人类可读输出有好几百 KB，白攒。
class NullBuf : public std::streambuf {
 protected:
  int overflow(int c) override { return traits_type::not_eof(c); }
  std::streamsize xsputn(const char*, std::streamsize n) override { return n; }
};

} // namespace

const char* jobStateName(JobState s) {
  switch (s) {
    case JobState::Queued: return "queued";
    case JobState::Running: return "running";
    case JobState::Done: return "done";
    case JobState::Cancelled: return "cancelled";
    case JobState::Failed: return "failed";
  }
  return "queued";
}

JobManager::JobManager(core::CoreContext& ctx) : ctx_(ctx) {}

JobManager::~JobManager() {
  {
    std::lock_guard<std::mutex> lock(mutex_);
    stopping_ = true;
    // 还在跑的那个也要停：析构多半发生在 yx_shutdown 里，用户已经在关窗口了，
    // 没人会等一个 200 首的任务转完。
    for (auto& job : jobs_) job->cancelFlag.store(true);
  }
  wakeup_.notify_all();
  if (worker_.joinable()) worker_.join();
}

std::string JobManager::start(const Options& options) {
  if (options.inputs.empty()) {
    throw std::runtime_error("invalid_arg: inputs must not be empty");
  }

  auto job = std::make_shared<Job>();
  job->options = options;
  job->info.jobId = util::uuidv7();
  job->info.state = JobState::Queued;
  job->info.format = formatName(options.format);
  job->info.quality = qualityName(options.quality);
  if (options.preset) job->info.preset = presetName(*options.preset);
  job->info.outDir = options.outDir;
  job->info.createdAt = core::CoreContext::nowMs();

  {
    std::lock_guard<std::mutex> lock(mutex_);
    if (stopping_) throw std::runtime_error("internal: shutting down");
    pruneFinished();
    jobs_.push_back(job);
    // worker 是懒启动的：大多数会话根本不转码，没必要为此常驻一个线程。
    if (!worker_.joinable()) {
      worker_ = std::thread([this] { workerLoop(); });
    }
  }
  wakeup_.notify_all();
  return job->info.jobId;
}

bool JobManager::cancel(std::string_view jobId) {
  bool cancelledSomething = false;
  // 排队中的任务在锁内就结了案，但它的 transcode.done 要等出了锁再发
  // （回调会一路走到 Dart 侧，持锁期间阻塞会让 list/start 跟着卡住）。
  std::vector<JobInfo> cancelledInQueue;
  {
    std::lock_guard<std::mutex> lock(mutex_);
    for (auto& job : jobs_) {
      const bool match = jobId.empty() ? job->info.state == JobState::Running
                                       : job->info.jobId == jobId;
      if (!match) continue;
      if (job->info.state == JobState::Running) {
        // 只是置标志位。真正的收尾（把状态改成 Cancelled、发 transcode.done）
        // 由 worker 线程做，否则"任务结束"会有两个来源，顺序不可控。
        job->cancelFlag.store(true);
        cancelledSomething = true;
      } else if (job->info.state == JobState::Queued) {
        // 还没轮到的任务可以当场结案：worker 根本没碰过它。
        job->cancelFlag.store(true);
        job->info.state = JobState::Cancelled;
        job->info.finishedAt = core::CoreContext::nowMs();
        cancelledInQueue.push_back(job->info);
        cancelledSomething = true;
      }
      if (!jobId.empty()) break;
    }
  }
  for (const auto& info : cancelledInQueue) {
    // 每个任务都必须有且只有一条 transcode.done，排队时被取消的也不例外——
    // 少了它，UI 上那一行会永远停在"排队中"。
    ctx_.events().emit("transcode.done", info.jobId,
                       Json{{"jobId", info.jobId},
                            {"state", jobStateName(info.state)},
                            {"summary", Json{{"done", 0},
                                             {"skipped", 0},
                                             {"failed", 0},
                                             {"total", info.total},
                                             {"elapsedMs", 0}}},
                            {"outDir", info.outDir},
                            {"errors", Json::array()}});
  }
  return cancelledSomething;
}

std::vector<JobInfo> JobManager::list() const {
  std::lock_guard<std::mutex> lock(mutex_);
  std::vector<JobInfo> out;
  out.reserve(jobs_.size());
  for (const auto& job : jobs_) out.push_back(job->info);
  return out;
}

std::optional<JobInfo> JobManager::get(std::string_view jobId) const {
  std::lock_guard<std::mutex> lock(mutex_);
  for (const auto& job : jobs_) {
    if (job->info.jobId == jobId) return job->info;
  }
  return std::nullopt;
}

void JobManager::wait() {
  std::unique_lock<std::mutex> lock(mutex_);
  idle_.wait(lock, [this] {
    if (busy_) return false;
    return std::none_of(jobs_.begin(), jobs_.end(),
                        [](const std::shared_ptr<Job>& j) {
                          return j->info.state == JobState::Queued;
                        });
  });
}

void JobManager::pruneFinished() {
  size_t finished = 0;
  for (const auto& job : jobs_) {
    if (job->info.state != JobState::Queued && job->info.state != JobState::Running) ++finished;
  }
  if (finished <= kMaxFinishedJobs) return;
  size_t toDrop = finished - kMaxFinishedJobs;
  for (auto it = jobs_.begin(); it != jobs_.end() && toDrop > 0;) {
    if ((*it)->info.state != JobState::Queued && (*it)->info.state != JobState::Running) {
      it = jobs_.erase(it);
      --toDrop;
    } else {
      ++it;
    }
  }
}

void JobManager::workerLoop() {
  for (;;) {
    std::shared_ptr<Job> job;
    {
      std::unique_lock<std::mutex> lock(mutex_);
      wakeup_.wait(lock, [this, &job] {
        if (stopping_) return true;
        for (auto& j : jobs_) {
          if (j->info.state == JobState::Queued) {
            job = j;
            return true;
          }
        }
        return false;
      });
      if (!job) return; // stopping_
      job->info.state = JobState::Running;
      job->info.startedAt = core::CoreContext::nowMs();
      busy_ = true;
    }

    runOne(job);

    {
      std::lock_guard<std::mutex> lock(mutex_);
      busy_ = false;
    }
    idle_.notify_all();
  }
}

void JobManager::runOne(const std::shared_ptr<Job>& job) {
  const std::string jobId = job->info.jobId;

  RunHooks hooks;
  hooks.cancelled = [job] { return job->cancelFlag.load(); };
  hooks.onEvent = [this, job, jobId](const Json& e) {
    const auto type = e.value("type", "");
    if (type == "job") {
      std::lock_guard<std::mutex> lock(mutex_);
      job->info.total = e.value("total", 0);
      // 输出目录在解析期可能是空的（§2.1 从输入推导），job 事件里才是最终值。
      job->info.outDir = e.value("out", std::string());
      return;
    }
    if (type == "progress") {
      {
        std::lock_guard<std::mutex> lock(mutex_);
        job->info.currentFile = e.value("file", std::string());
      }
      // §4.3：进度事件节流，键是 (type, jobId)，两个任务之间互不压制。
      // **在锁外发**——回调会一路走到 Dart 侧，持锁期间阻塞会让 cancel/list
      // 跟着卡住。
      ctx_.events().emitThrottled("transcode.progress", jobId,
                                  Json{{"jobId", jobId},
                                       {"done", e.value("done", 0)},
                                       {"total", e.value("total", 0)},
                                       {"file", e.value("file", std::string())}});
      return;
    }
    if (type == "done" || type == "skip") {
      std::lock_guard<std::mutex> lock(mutex_);
      if (type == "done") {
        ++job->info.done;
      } else {
        ++job->info.skipped;
      }
      return;
    }
    if (type == "error") {
      std::lock_guard<std::mutex> lock(mutex_);
      ++job->info.failed;
      if (job->info.errors.size() < kMaxErrors) {
        job->info.errors.push_back(JobError{e.value("file", std::string()),
                                            e.value("code", std::string()),
                                            e.value("message", std::string())});
      }
      return;
    }
    // summary 不在这里用：计数以上面这几条为准，最终状态由 runOne 自己写，
    // 免得"谁来收尾"有两个答案。
  };

  NullBuf sink;
  std::ostream devnull(&sink);
  std::ostringstream diag; // run() 的 err 只在整任务失败时有用，量很小

  RunResult result;
  std::string failure;
  try {
    result = run(job->options, devnull, diag, std::move(hooks));
  } catch (const std::exception& e) {
    // run() 文档上说不抛，但它背后是文件系统和线程——真抛出来的时候，
    // 让一个后台线程带着异常终止整个进程是最糟的结局。
    failure = std::string("internal: ") + e.what();
  }

  JobInfo snapshot;
  {
    std::lock_guard<std::mutex> lock(mutex_);
    if (!failure.empty()) {
      job->info.state = JobState::Failed;
      job->info.error = failure;
    } else if (result.exitCode == 3) {
      job->info.state = JobState::Failed;
      job->info.error = "input_error: " + diag.str();
    } else if (result.exitCode == 4) {
      job->info.state = JobState::Failed;
      job->info.error = "ffmpeg_missing: " + diag.str();
    } else if (result.cancelled) {
      job->info.state = JobState::Cancelled;
    } else {
      // §6.6：退出码 1（部分文件失败）不算任务失败，汇总展示即可。
      job->info.state = JobState::Done;
    }
    job->info.finishedAt = core::CoreContext::nowMs();
    job->info.currentFile.clear();
    snapshot = job->info;
  }

  // §4.3：transcode.done 必发且只发一次，取消和失败也走这一条——Dart 侧
  // 只要监听它就能把 UI 从"转换中"切回去，用 state 区分结局。
  Json payload{
      {"jobId", jobId},
      {"state", jobStateName(snapshot.state)},
      {"summary",
       Json{{"done", snapshot.done},
            {"skipped", snapshot.skipped},
            {"failed", snapshot.failed},
            {"total", snapshot.total},
            {"elapsedMs", snapshot.finishedAt - snapshot.startedAt}}},
      {"outDir", snapshot.outDir},
  };
  if (!snapshot.error.empty()) payload["error"] = snapshot.error;
  Json errors = Json::array();
  for (const auto& e : snapshot.errors) {
    errors.push_back(Json{{"file", e.file}, {"code", e.code}, {"message", e.message}});
  }
  payload["errors"] = std::move(errors);
  ctx_.events().emit("transcode.done", jobId, payload);
}

} // namespace yinxia::transcode
