#include "scan/parse_pool.h"

#include <algorithm>

#include "cover/cover_cache.h"
#include "cover/cover_extractor.h"
#include "meta/tag_reader.h"
#include "scan/walker.h"

namespace fs = std::filesystem;

namespace yinxia::scan {

struct ParsePool::Job {
  std::string rootId;
  const fs::path* rootPath = nullptr;
  const std::vector<ChangedFile>* batch = nullptr;
  const std::vector<std::size_t>* order = nullptr;
  const std::function<bool()>* cancelled = nullptr;
  std::vector<std::optional<meta::BuildResult>>* out = nullptr;
};

namespace {

unsigned pickWorkerCount(unsigned requested) {
  if (requested > 0) return requested;
  unsigned hw = std::thread::hardware_concurrency();
  if (hw == 0) hw = 2;
  // 上限 8：再多的线程只是在同一块盘上抢 IO，解码也不是瓶颈。
  return std::clamp(hw, 1u, 8u);
}

} // namespace

meta::BuildResult ParsePool::parseOne(const std::string& rootId,
                                      const fs::path& rootPath,
                                      const ChangedFile& changed) {
  const auto path = resolvePath(rootPath, changed.file.relativePath);

  std::optional<meta::RawTags> tags;
  try {
    tags = meta::readTags(path);
  } catch (...) {
    // 单个文件炸掉不该带走整次扫描：当成"读不出标签"处理，照样入库。
    tags.reset();
  }

  auto result = meta::buildTrack(rootId, changed.file, tags);
  result.input.coverId = coverIdFor(path);
  return result;
}

std::optional<std::string> ParsePool::coverIdFor(const fs::path& audioFile) {
  if (covers_ == nullptr) return std::nullopt;

  try {
    // §6.2 第一级：内嵌图。注意这里会把文件再打开一次（meta::readTags 刚开过
    // 一次），代价是一次扫描多一轮 IO + 标签解析。等 §6.1 的性能目标真被这件事
    // 卡住，再把取图并进 tag_reader 里一次读完——那会让 RawTags 背上图片字节，
    // 是个更大的改动，不值得在没有实测数据之前做。
    if (auto embedded = cover::extractEmbedded(audioFile)) {
      if (auto stored = covers_->put(*embedded)) return stored->coverId;
    }
  } catch (...) {
    // 封面取不出来不该影响这首歌入库——没有封面比没有曲目好。
  }
  return sidecarCoverId(audioFile);
}

std::optional<std::string> ParsePool::sidecarCoverId(const fs::path& audioFile) {
  const auto dir = audioFile.parent_path().string();
  {
    std::lock_guard<std::mutex> lock(sidecarMutex_);
    auto it = sidecarMemo_.find(dir);
    if (it != sidecarMemo_.end()) return it->second;
  }

  std::optional<std::string> coverId;
  try {
    if (auto image = cover::findSidecar(audioFile)) {
      if (auto stored = covers_->put(*image)) coverId = stored->coverId;
    }
  } catch (...) {
    coverId.reset();
  }

  std::lock_guard<std::mutex> lock(sidecarMutex_);
  // 两个 worker 同时撞上同一个目录时会各算一遍、后写的覆盖先写的。不加锁去
  // 抢是故意的：结果只取决于目录内容，两边算出来必然相同，而为了省这点重复
  // 工作去持锁做 IO，反而会把所有 worker 串起来。
  sidecarMemo_[dir] = coverId;
  return coverId;
}

ParsePool::ParsePool(unsigned workers, cover::CoverCache* covers) : covers_(covers) {
  auto count = pickWorkerCount(workers);
  threads_.reserve(count);
  for (unsigned i = 0; i < count; ++i) {
    threads_.emplace_back([this] { workerLoop(); });
  }
}

ParsePool::~ParsePool() {
  {
    std::lock_guard<std::mutex> lock(mutex_);
    stopping_ = true;
  }
  jobReady_.notify_all();
  for (auto& t : threads_) {
    if (t.joinable()) t.join();
  }
}

std::vector<std::optional<meta::BuildResult>> ParsePool::parse(
    std::string_view rootId,
    const fs::path& rootPath,
    const std::vector<ChangedFile>& batch,
    const std::function<bool()>& cancelled) {
  std::vector<std::optional<meta::BuildResult>> out(batch.size());
  if (batch.empty()) return out;

  Job job;
  job.rootId = std::string(rootId);
  job.rootPath = &rootPath;
  job.batch = &batch;
  const auto order = processingOrder(batch);
  job.order = &order;
  job.cancelled = &cancelled;
  job.out = &out;

  std::unique_lock<std::mutex> lock(mutex_);
  job_ = &job;
  nextIndex_ = 0;
  activeWorkers_ = threads_.size();
  ++generation_;
  jobReady_.notify_all();
  // 同步等这一批跑完：调用方（scanner 的单写线程）接着就要把结果写库。
  jobDone_.wait(lock, [this] { return activeWorkers_ == 0; });
  job_ = nullptr;
  return out;
}

std::vector<std::size_t> ParsePool::processingOrder(const std::vector<ChangedFile>& batch) {
  // 目录 -> 这一批里落在该目录的下标。有序 map 只是为了结果稳定、好测。
  // 相对路径是字符串（分隔符可能是 `/` 也可能是 `\`），直接截到最后一个分隔符之前
  // 当目录名，不绕道 fs::path（那条路在 Windows 上要做一次编码转换）。
  std::map<std::string, std::vector<std::size_t>> groups;
  for (std::size_t i = 0; i < batch.size(); ++i) {
    const std::string& path = batch[i].file.relativePath;
    const auto slash = path.find_last_of("/\\");
    groups[slash == std::string::npos ? std::string() : path.substr(0, slash)].push_back(i);
  }
  std::vector<std::size_t> order;
  order.reserve(batch.size());
  for (std::size_t round = 0; order.size() < batch.size(); ++round) {
    for (const auto& [dir, indices] : groups) {
      if (round < indices.size()) order.push_back(indices[round]);
    }
  }
  return order;
}

void ParsePool::workerLoop() {
  std::size_t lastGeneration = 0;
  for (;;) {
    Job* job = nullptr;
    {
      std::unique_lock<std::mutex> lock(mutex_);
      jobReady_.wait(lock, [this, lastGeneration] {
        return stopping_ || generation_ != lastGeneration;
      });
      if (stopping_) return;
      lastGeneration = generation_;
      job = job_;
    }

    if (job != nullptr) {
      for (;;) {
        std::size_t index = 0;
        {
          std::lock_guard<std::mutex> lock(mutex_);
          index = nextIndex_++;
        }
        if (index >= job->order->size()) break;
        // 取消检查放在取到任务之后：已经开工的那条跑完，不留半成品。
        if (job->cancelled != nullptr && *job->cancelled && (*job->cancelled)()) break;
        const std::size_t i = (*job->order)[index];
        (*job->out)[i] = parseOne(job->rootId, *job->rootPath, (*job->batch)[i]);
      }
    }

    {
      std::lock_guard<std::mutex> lock(mutex_);
      if (--activeWorkers_ == 0) jobDone_.notify_all();
    }
  }
}

} // namespace yinxia::scan
