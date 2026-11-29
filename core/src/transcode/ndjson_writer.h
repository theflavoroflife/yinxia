// transcode.md §3 的 NDJSON 事件输出。
//
// 两个硬约束来自那一节，都值得在这里写死而不是靠调用方自觉：
//   1. "不出现非 JSON 行"——所以这个 writer 独占一个流，别的东西（日志、
//      ffmpeg 的 stderr）一律不许往里写；
//   2. "进程结束前必须输出且仅输出一条 summary"——所以 summary 由析构函数
//      兜底，异常路径上也跑得到。
#pragma once

#include <cstdint>
#include <iosfwd>
#include <string>

#include "options.h"
#include "util/json.h"

namespace yinxia::transcode {

/// transcode.md §3 的固定错误码枚举。做成枚举而不是字符串，是因为它在契约里
/// 就是闭集合，UI 会按它分支（§6.2 那种"可见提示 vs 上报日志"的分流）。
enum class ErrorCode {
  DecodeFailed,
  UnsupportedFormat,
  WriteFailed,
  TooLarge,
  DrmProtected,
  Internal,
};

const char* errorCodeName(ErrorCode c);

/// 一次任务的最终统计，对应 `summary` 行。
struct Summary {
  int done = 0;
  int skipped = 0;
  int failed = 0;
  int total = 0;
  int64_t elapsedMs = 0;
};

/// §3 每种事件的 JSON 构造，和"往流上写"分开。
///
/// 分开的理由是**同一组事件有两个消费者**：`yinxia-convert` 把它们 dump 成
/// NDJSON 写进 stdout，而核心内嵌调用（`transcode.start`，§9.1）要的是对象
/// 本身，好改个 `type` 前缀直接当 `transcode.*` 事件发出去。两边共用这里的
/// 构造函数，字段名就不会在某一天悄悄分叉。
namespace events {

Json job(const Options& options, int total, const std::string& outDir);
Json progress(int done, int total, const std::string& file);
Json done(const std::string& file, const std::string& out, int64_t bytes, int64_t ms);
Json skip(const std::string& file, const std::string& reason);
Json error(const std::string& file, ErrorCode code, const std::string& message);
Json summary(const Summary& s);

} // namespace events

/// 往一个流上写 NDJSON。非 `--json` 模式下不该创建它（那时走人类可读输出）。
///
/// 不是线程安全的：job_runner 会从多个工作线程产出事件，必须自己串行化之后
/// 再调这里。把锁放在 writer 里会给人"随便调就行"的错觉，而真正需要顺序保证
/// 的是**事件之间的先后**（job 必须第一条、summary 必须最后一条），那不是一把
/// 锁能解决的。
class NdjsonWriter {
 public:
  explicit NdjsonWriter(std::ostream& out);

  /// 析构时若还没写过 summary，补一条全零的——契约要求"必须输出"，
  /// 哪怕是因为异常提前退出。
  ~NdjsonWriter();

  NdjsonWriter(const NdjsonWriter&) = delete;
  NdjsonWriter& operator=(const NdjsonWriter&) = delete;

  /// 第一条：任务参数回显。
  void job(const Options& options, int total, const std::string& outDir);

  /// 进度。`file` 是相对输入根目录的路径（§3 字段约定）。
  void progress(int done, int total, const std::string& file);

  void done(const std::string& file, const std::string& out, int64_t bytes, int64_t ms);

  /// `reason` 取 `target_exists` / `same_format` 等，和 error code 不是一回事：
  /// 跳过不是失败，不影响退出码。
  void skip(const std::string& file, const std::string& reason);

  void error(const std::string& file, ErrorCode code, const std::string& message);

  /// 最后一条。重复调用只有第一次生效——契约是"仅输出一条"。
  void summary(const Summary& s);

  /// 已经写过 summary 了吗。测试和析构兜底用。
  bool summaryWritten() const { return summaryWritten_; }

 private:
  void writeLine(const std::string& json);

  std::ostream& out_;
  bool summaryWritten_ = false;
};

} // namespace yinxia::transcode
