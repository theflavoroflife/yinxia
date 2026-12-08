#pragma once
#include <condition_variable>
#include <cstddef>
#include <filesystem>
#include <functional>
#include <map>
#include <mutex>
#include <optional>
#include <string>
#include <string_view>
#include <thread>
#include <unordered_map>
#include <vector>

#include "meta/track_builder.h"
#include "scan/diff.h"

namespace yinxia::cover {
class CoverCache;
}

namespace yinxia::scan {

// design.md §14.3 `parse_pool`：把 meta::readTags + meta::buildTrack 分发给 N 个
// worker，结果按输入顺序汇总回来交给单写线程（§6.1 第三段，CPU 密集）。
//
// 为什么是"每批同步等待"而不是全异步队列：commit 阶段每 200 条一个事务，
// 顺序写入才能让 scan.progress 的计数单调；一批 parse 完再交给写线程，逻辑
// 简单得多，而每批 200~500 个文件已经足够喂饱所有 worker。
//
// 线程在构造时就起好，整次扫描复用——parse 一批建一次线程的开销在 1 万首的
// 规模下不可忽略。
//
// 封面（§6.2）也在这里顺手取：它是纯 CPU+IO 的活，跟标签解析一样该并行，
// 而且必须在 commit 之前算完——`tracks.cover_id` 和曲目本身是同一次 upsert。
class ParsePool {
 public:
  // workers = 0 表示按 CPU 核数自动选（至少 1，最多 8：再多也是在抢磁盘）。
  // covers = nullptr 表示不提取封面（没有数据目录的场景，见 CoreContext::covers）。
  explicit ParsePool(unsigned workers = 0, cover::CoverCache* covers = nullptr);
  ~ParsePool();
  ParsePool(const ParsePool&) = delete;
  ParsePool& operator=(const ParsePool&) = delete;

  std::size_t workerCount() const { return threads_.size(); }

  // 并行解析一批文件，返回与 batch 等长的结果：
  //   - 有值 = 这条已经解析好，可以入库；
  //   - nullopt = 被取消，没轮到它（已经开工的那几条会跑完，不会半途丢弃）。
  // 单个文件解析失败（文件被占用、格式损坏）不会让整批失败——退化成"没有标签"
  // 的那条路径，标题走文件名兜底，并计入 needsMeta。
  std::vector<std::optional<meta::BuildResult>> parse(
      std::string_view rootId,
      const std::filesystem::path& rootPath,
      const std::vector<ChangedFile>& batch,
      const std::function<bool()>& cancelled = {});

  // 一批文件派给 worker 的先后：按所在目录分组，各组轮流出一个。扫描顺序上同一张
  // 专辑的歌是连着的，而专辑封面整张专辑共用——连着派的话几个 worker 会同时去存
  // 同一张封面（§14.5 的 `CoverCache::put` 得让它们排队）。交错开之后同时开工的
  // 几个文件多半来自不同目录，封面这个最贵的一步才能真正并行。
  // 返回的是下标的一个排列；parse 的返回值仍按输入顺序，不受它影响。
  static std::vector<std::size_t> processingOrder(const std::vector<ChangedFile>& batch);

 private:
  struct Job;

  void workerLoop();
  meta::BuildResult parseOne(const std::string& rootId,
                             const std::filesystem::path& rootPath,
                             const ChangedFile& changed);

  // §6.2 封面优先级的前两级。内嵌图必须每个文件各看一遍（同目录下不同曲目
  // 完全可以带不同的内嵌封面），sidecar 则整个目录共用一张，所以只有后者能缓存。
  std::optional<std::string> coverIdFor(const std::filesystem::path& audioFile);
  std::optional<std::string> sidecarCoverId(const std::filesystem::path& audioFile);

  std::vector<std::thread> threads_;
  std::mutex mutex_;
  std::condition_variable jobReady_;
  std::condition_variable jobDone_;
  Job* job_ = nullptr;
  std::size_t nextIndex_ = 0;
  std::size_t activeWorkers_ = 0;
  std::size_t generation_ = 0;
  bool stopping_ = false;

  cover::CoverCache* covers_ = nullptr;
  // 目录路径 -> 该目录的 sidecar 封面 id（没有就是 nullopt）。一张专辑十几首歌
  // 共用一个 cover.jpg，每首都去枚举一遍目录再读几 MB 图片的话，这件事会主导
  // 整次扫描的耗时（§6.1 的"1 万首 90 秒"）。缓存只活在一次扫描的范围内。
  // 单独一把锁：它跟上面那套任务分发的 mutex_ 没有关系，合用只会互相拖慢。
  std::mutex sidecarMutex_;
  std::unordered_map<std::string, std::optional<std::string>> sidecarMemo_;
};

} // namespace yinxia::scan
