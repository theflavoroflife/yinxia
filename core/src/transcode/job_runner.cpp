#include "job_runner.h"

#include <algorithm>
#include <atomic>
#include <chrono>
#include <filesystem>
#include <mutex>
#include <optional>
#include <ostream>
#include <system_error>
#include <thread>
#include <vector>

#include "encode.h"
#include "plan.h"
#include "probe.h"
#include "process.h"
#include "util/log.h"
#include "util/paths.h"

namespace yinxia::transcode {
namespace {

namespace fs = std::filesystem;
using Clock = std::chrono::steady_clock;

/// Walkman 这类设备的单文件上限（§1）。FAT32 的 4 GiB 减一。
constexpr int64_t kMaxOutputBytes = 4LL * 1024 * 1024 * 1024 - 1;

int64_t elapsedMs(Clock::time_point from) {
  return std::chrono::duration_cast<std::chrono::milliseconds>(Clock::now() - from).count();
}

/// ffmpeg 的错误通常在 stderr 的最后一行。整段塞进 JSON 会让一条事件几 KB，
/// UI 里也没法看。截断落在 UTF-8 字符边界上：从中文文件名中间劈开会留下
/// 半个字符，事件 JSON 就不合法了。
std::string lastLine(const std::string& text, size_t cap = 300) {
  size_t end = text.find_last_not_of(" \t\r\n");
  if (end == std::string::npos) return {};
  size_t begin = text.find_last_of('\n', end);
  begin = begin == std::string::npos ? 0 : begin + 1;
  auto line = text.substr(begin, end - begin + 1);
  if (line.size() > cap) {
    size_t cut = cap;
    // 退到一个不是续字节（10xxxxxx）的位置，那里是某个字符的开头。
    while (cut > 0 && (static_cast<unsigned char>(line[cut]) & 0xC0) == 0x80) --cut;
    line = line.substr(0, cut) + "…";
  }
  return line;
}

int64_t fileSize(const fs::path& p) {
  std::error_code ec;
  auto n = fs::file_size(util::win32Extended(p), ec);
  return ec ? 0 : static_cast<int64_t>(n);
}

/// 一条事件。执行是多线程的，但事件必须串行写出去（NdjsonWriter 刻意不加锁，
/// 理由见它的头文件），所以工作线程产出这个结构，由一把锁统一落盘。
struct Event {
  enum class Kind { Done, Skip, Error } kind = Kind::Done;
  std::string file;
  std::string out;
  int64_t bytes = 0;
  int64_t ms = 0;
  std::string reason;
  ErrorCode code = ErrorCode::Internal;
  std::string message;
};

/// 事件的三种出口：NDJSON、给人看的文本、内嵌调用的回调。做成一个类是为了
/// 让 run() 里不必到处写 `if (options.json)`。
class Reporter {
 public:
  Reporter(const Options& options, std::ostream& out, std::function<void(const Json&)> onEvent)
      : json_(options.json), dryRun_(options.dryRun), out_(out), onEvent_(std::move(onEvent)) {
    if (json_) writer_.emplace(out);
  }

  void job(const Options& options, int total, const std::string& outDir) {
    hook(events::job(options, total, outDir));
    if (json_) {
      writer_->job(options, total, outDir);
      return;
    }
    out_ << "共 " << total << " 个文件 → " << outDir << "（" << formatName(options.format);
    if (options.format != Format::Flac) out_ << " / " << qualityName(options.quality);
    out_ << "）\n";
    if (options.dryRun) out_ << "--dry-run：只列计划，不写文件\n";
    out_.flush();
  }

  void progress(int done, int total, const std::string& file) {
    hook(events::progress(done, total, file));
    if (json_) {
      writer_->progress(done, total, file);
      return;
    }
    // 人类可读模式下进度和结果合并成一行，在 emit() 里打印；这里只记位置。
    prefix_ = "[" + std::to_string(done + 1) + "/" + std::to_string(total) + "] ";
  }

  void emit(const Event& e) {
    switch (e.kind) {
      case Event::Kind::Done: hook(events::done(e.file, e.out, e.bytes, e.ms)); break;
      case Event::Kind::Skip: hook(events::skip(e.file, e.reason)); break;
      case Event::Kind::Error: hook(events::error(e.file, e.code, e.message)); break;
    }
    if (json_) {
      switch (e.kind) {
        case Event::Kind::Done: writer_->done(e.file, e.out, e.bytes, e.ms); return;
        case Event::Kind::Skip: writer_->skip(e.file, e.reason); return;
        case Event::Kind::Error: writer_->error(e.file, e.code, e.message); return;
      }
      return;
    }
    switch (e.kind) {
      case Event::Kind::Done:
        out_ << prefix_ << e.file << " → " << e.out << "\n";
        break;
      case Event::Kind::Skip:
        // dry-run 在事件流里老实发的是 skip（§3 的类型是闭集合），但给人看的
        // 那一路没有这个约束，"跳过（dry_run）"读起来像是出了什么问题，
        // 而用户要的恰恰是"它打算把这个文件放到哪儿"。
        if (dryRun_ && e.reason == "dry_run") {
          out_ << prefix_ << e.file << " → " << e.out << "\n";
        } else {
          out_ << prefix_ << e.file << "  跳过（" << e.reason << "）\n";
        }
        break;
      case Event::Kind::Error:
        out_ << prefix_ << e.file << "  失败：" << errorCodeName(e.code) << " " << e.message
             << "\n";
        break;
    }
    out_.flush();
  }

  /// 只在人类可读的 --dry-run 下用：把真正会执行的命令打出来。
  void command(const std::string& line) {
    if (json_) return;
    out_ << "        " << line << "\n";
  }

  void summary(const Summary& s) {
    // "必须输出且仅输出一条"（§3）对两个出口都成立。NdjsonWriter 自己也有
    // 这个保证，但回调那一路没有，所以闸门放在这里统一管。
    if (summaryDone_) return;
    summaryDone_ = true;
    hook(events::summary(s));
    if (json_) {
      writer_->summary(s);
      return;
    }
    out_ << "完成 " << s.done << "，跳过 " << s.skipped << "，失败 " << s.failed << "，共 "
         << s.total << "，用时 " << (s.elapsedMs / 1000.0) << "s\n";
    out_.flush();
  }

  /// 提前 return 的路径（输入不存在、找不到 ffmpeg）也得有那一条 summary，
  /// 否则等着它收尾的消费者会把进度条永远停在那儿。只对机器那两个出口兜底：
  /// 人在终端上已经从 stderr 看到原因了，再补一行全零的统计只是噪音。
  ~Reporter() {
    if (json_ || onEvent_) summary(Summary{});
  }

 private:
  void hook(const Json& e) {
    if (onEvent_) onEvent_(e);
  }

  bool json_;
  bool dryRun_;
  bool summaryDone_ = false;
  std::ostream& out_;
  std::function<void(const Json&)> onEvent_;
  std::optional<NdjsonWriter> writer_;
  std::string prefix_;
};

/// 执行一个 Encode/Copy 条目。只负责产出结果，不碰事件流。
Event execute(const Options& options, const std::string& ffmpeg, const InputEntry& entry,
              const ItemPlan& item, const std::optional<SourceInfo>& source) {
  Event ev;
  ev.file = entry.relative;
  ev.out = item.outputRelative;
  const auto started = Clock::now();

  std::error_code ec;
  // 输出路径同样是用户挑的目录 + `<相对路径>.<格式>`，超 MAX_PATH 很现实；
  // ffmpeg 那一侧由 longPath（plan.cpp，转调 util::win32Extended）负责。
  // 建目录走 createDirs：create_directories 在前缀路径上死循环（paths.h）。
  util::createDirs(item.output.parent_path(), ec);
  if (ec) {
    ev.kind = Event::Kind::Error;
    ev.code = ErrorCode::WriteFailed;
    ev.message = "无法创建输出目录：" + ec.message();
    return ev;
  }

  // 先写临时文件再改名。直接写目标路径的话，中途被 Ctrl-C 会留下一个
  // "存在但是半截"的文件，而 §5 承诺"可安全中断后重跑"——重跑时它会被
  // 当成已完成而跳过，用户永远拿不到完整的那一份。
  auto tmp = item.output;
  tmp += ".part";
  fs::remove(util::win32Extended(tmp), ec);

  if (item.action == ItemAction::Copy) {
    fs::copy_file(util::win32Extended(entry.path), util::win32Extended(tmp),
                  fs::copy_options::overwrite_existing, ec);
    if (ec) {
      const std::string why = ec.message(); // 先取：下面的 remove 会覆盖 ec
      fs::remove(util::win32Extended(tmp), ec);
      ev.kind = Event::Kind::Error;
      ev.code = ErrorCode::WriteFailed;
      ev.message = "复制失败：" + why;
      return ev;
    }
  } else {
    const auto info = source.value_or(SourceInfo{});
    auto args = buildEncodeArgs(options, info, longPath(entry.path), longPath(tmp));
    auto r = runProcess(ffmpeg, args);
    if (!r.launched) {
      fs::remove(util::win32Extended(tmp), ec);
      ev.kind = Event::Kind::Error;
      ev.code = ErrorCode::Internal;
      ev.message = "无法启动 ffmpeg";
      return ev;
    }
    if (r.exitCode != 0) {
      fs::remove(util::win32Extended(tmp), ec);
      ev.kind = Event::Kind::Error;
      // ffmpeg 不区分"读不懂"和"写不出去"，都是非零退出。按它的话术猜一下，
      // 猜不准就落到 decode_failed——绝大多数情况确实是源文件的问题。
      const auto tail = lastLine(r.err);
      ev.code = tail.find("No such file") != std::string::npos ||
                        tail.find("Permission denied") != std::string::npos
                    ? ErrorCode::WriteFailed
                    : ErrorCode::DecodeFailed;
      ev.message = tail.empty() ? "ffmpeg 退出码 " + std::to_string(r.exitCode)
                                : "ffmpeg: " + tail;
      return ev;
    }
  }

  const int64_t bytes = fileSize(tmp);
  if (bytes > kMaxOutputBytes) {
    // §1：「输出单文件超过 4 GB 时报错，而不是静默生成」。临时文件直接删掉，
    // 留着只会在下次重跑时被当成完成品。
    fs::remove(util::win32Extended(tmp), ec);
    ev.kind = Event::Kind::Error;
    ev.code = ErrorCode::TooLarge;
    ev.message = "输出超过 4 GB（" + std::to_string(bytes) + " 字节）";
    return ev;
  }

  // 不先删目标：rename 自己会替换已存在的目标（libstdc++ 在 Windows 上走
  // MoveFileExW + REPLACE_EXISTING）。先删再改名的话，改名一失败（杀软/索引器
  // 正占着 .part）就把用户原有的那份输出也搭进去了。
  fs::rename(util::win32Extended(tmp), util::win32Extended(item.output), ec);
  if (ec) {
    const std::string why = ec.message(); // 先取：下面的 remove 会覆盖 ec
    fs::remove(util::win32Extended(tmp), ec);
    ev.kind = Event::Kind::Error;
    ev.code = ErrorCode::WriteFailed;
    ev.message = "无法写入目标文件：" + why;
    return ev;
  }

  ev.kind = Event::Kind::Done;
  ev.bytes = bytes;
  ev.ms = elapsedMs(started);
  return ev;
}

} // namespace

RunResult run(const Options& options, std::ostream& out, std::ostream& err, RunHooks hooks) {
  RunResult result;
  const auto started = Clock::now();

  // 取消检查包一层：hooks.cancelled 可能为空（命令行那一路），每个调用点
  // 都写一遍判空会把下面的循环搞得很难读。
  auto cancelled = [&] { return hooks.cancelled && hooks.cancelled(); };

  // Reporter 要在任何可能提前 return 的分支之前建好：它的析构会补一条
  // summary，而 §3 要求"进程结束前必须输出且仅输出一条 summary"——包括
  // 参数没问题但 ffmpeg 找不到这种走不到正常收尾的路径。
  Reporter reporter(options, out, std::move(hooks.onEvent));

  auto collected = collectInputs(options.inputs);
  if (!collected.error.empty()) {
    err << collected.error << "\n";
    result.exitCode = 3; // §2.3：输入路径不存在或不可读
    return result;
  }

  const std::string ffmpeg = findFfmpeg(options.ffmpeg);
  if (ffmpeg.empty()) {
    // --dry-run 也要 ffmpeg：预览的意义在于和真跑一致，而"复制还是重编码"
    // 这个决定依赖 ffprobe 的探测结果。拿不到就只能给出一份会骗人的预览。
    err << "未找到 ffmpeg"
        << (options.ffmpeg.empty() ? "（可用 --ffmpeg 指定）" : "：" + options.ffmpeg) << "\n";
    result.exitCode = 4; // §2.3
    return result;
  }
  const std::string ffprobe = ffprobeFor(ffmpeg);
  if (ffprobe.empty()) {
    // 不致命，但结果会不一样：探测不到源格式，「已是目标格式就复制」和按
    // 源采样率/位深选参数全都退化成一律重编码。别让它悄无声息。
    const std::string warning = "未在 ffmpeg 旁边找到 ffprobe：将不探测源文件，一律重新编码";
    err << warning << "\n";
    util::logWarn("transcode: " + warning + "（ffmpeg=" + ffmpeg + "）");
  }

  const fs::path outDir =
      options.outDir.empty() ? defaultOutDir(options.inputs, options.format) : fs::path(options.outDir);

  // —— 阶段一：并行探测 ——
  // 放在执行之前是为了拿到准确的 total（§3 的 job 事件第一条就要它），
  // 也为了让规划阶段能串行跑出稳定的重名编号。
  const int total = static_cast<int>(collected.entries.size());
  std::vector<std::optional<SourceInfo>> sources(collected.entries.size());
  {
    std::atomic<size_t> next{0};
    const int workers = std::max(1, std::min(options.jobs, total));
    std::vector<std::thread> pool;
    pool.reserve(static_cast<size_t>(workers));
    for (int i = 0; i < workers; ++i) {
      pool.emplace_back([&] {
        for (size_t idx = next.fetch_add(1); idx < collected.entries.size();
             idx = next.fetch_add(1)) {
          if (cancelled()) break;
          const auto& e = collected.entries[idx];
          if (isDrmExtension(e.path.extension().string())) continue; // 不去碰加密容器
          sources[idx] = probeFile(ffprobe, longPath(e.path));
        }
      });
    }
    for (auto& t : pool) t.join();
  }

  // —— 阶段二：串行规划。重名编号必须是确定的，否则两次跑出来的文件名不一样 ——
  NameRegistry names;
  for (const auto& entry : collected.entries) names.reserveInput(entry.path);
  std::vector<ItemPlan> plans;
  plans.reserve(collected.entries.size());
  for (size_t i = 0; i < collected.entries.size(); ++i) {
    plans.push_back(planItem(options, outDir, collected.entries[i], sources[i], names));
  }

  reporter.job(options, total, outDir.string());

  // —— 阶段三：执行 ——
  std::mutex reportMutex;
  std::atomic<int> finished{0};
  std::atomic<int> done{0};
  std::atomic<int> skipped{0};
  std::atomic<int> failed{0};

  auto report = [&](size_t idx, const Event& ev) {
    std::lock_guard<std::mutex> lock(reportMutex);
    reporter.progress(finished.fetch_add(1), total, collected.entries[idx].relative);
    reporter.emit(ev);
  };

  auto handle = [&](size_t idx) {
    const auto& entry = collected.entries[idx];
    const auto& item = plans[idx];

    Event ev;
    ev.file = entry.relative;
    switch (item.action) {
      case ItemAction::Fail:
        ev.kind = Event::Kind::Error;
        ev.code = item.errorCode;
        ev.message = item.errorMessage;
        failed.fetch_add(1);
        report(idx, ev);
        return;
      case ItemAction::Skip:
        ev.kind = Event::Kind::Skip;
        ev.reason = item.skipReason;
        skipped.fetch_add(1);
        report(idx, ev);
        return;
      case ItemAction::Copy:
      case ItemAction::Encode:
        break;
    }

    if (options.dryRun) {
      // 什么都没写，就老实说跳过了。§3 的事件类型是闭集合，没有"计划"这一种，
      // 硬塞一条 done 会让消费者以为文件已经在那儿了。
      ev.kind = Event::Kind::Skip;
      ev.reason = "dry_run";
      ev.out = item.outputRelative;
      skipped.fetch_add(1);
      {
        std::lock_guard<std::mutex> lock(reportMutex);
        reporter.progress(finished.fetch_add(1), total, entry.relative);
        reporter.emit(ev);
        if (item.action == ItemAction::Copy) {
          reporter.command("copy → " + item.output.string());
        } else {
          reporter.command(formatCommand(
              [&] {
                auto argv = buildEncodeArgs(options, sources[idx].value_or(SourceInfo{}),
                                            entry.path.string(), item.output.string());
                argv.insert(argv.begin(), ffmpeg);
                return argv;
              }()));
        }
      }
      return;
    }

    ev = execute(options, ffmpeg, entry, item, sources[idx]);
    if (ev.kind == Event::Kind::Error) {
      failed.fetch_add(1);
    } else {
      done.fetch_add(1);
    }
    report(idx, ev);
  };

  {
    std::atomic<size_t> next{0};
    const int workers = std::max(1, std::min(options.jobs, total));
    std::vector<std::thread> pool;
    pool.reserve(static_cast<size_t>(workers));
    for (int i = 0; i < workers; ++i) {
      pool.emplace_back([&] {
        for (size_t idx = next.fetch_add(1); idx < collected.entries.size();
             idx = next.fetch_add(1)) {
          // 取消只是不再**派发**新文件，已经开工的那个会跑完：半路杀掉
          // ffmpeg 只会多留一个 .part 要清理，而等它结束最多几秒。
          if (cancelled()) break;
          handle(idx);
        }
      });
    }
    for (auto& t : pool) t.join();
  }

  result.summary.done = done.load();
  result.summary.skipped = skipped.load();
  result.summary.failed = failed.load();
  result.summary.total = total;
  result.summary.elapsedMs = elapsedMs(started);
  result.cancelled = cancelled();
  reporter.summary(result.summary);

  // §2.3：0 = 全部成功（或被跳过），1 = 有文件失败。
  result.exitCode = result.summary.failed > 0 ? 1 : 0;
  return result;
}

} // namespace yinxia::transcode
