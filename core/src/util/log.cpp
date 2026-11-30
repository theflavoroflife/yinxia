#include "util/log.h"

#include <atomic>
#include <memory>
#include <mutex>
#include <system_error>
#include <vector>

#include <spdlog/sinks/rotating_file_sink.h>
#include <spdlog/sinks/stdout_color_sinks.h>
#include <spdlog/spdlog.h>

namespace fs = std::filesystem;

namespace yinxia::util {

namespace {

/// 装/卸日志时才抢它。写日志本身**不**在这把锁里——只在它底下复制一份
/// shared_ptr，真正的输出由 spdlog 的 `_mt` sink 自己保证线程安全。
std::mutex g_mutex;
std::shared_ptr<spdlog::logger> g_logger;
fs::path g_file;

/// initLogging 的调用次数。一个进程里可以有两个 `yx_ctx`（测试里就有），
/// 第一个 `yx_shutdown` 不该把另一个的日志掐掉。
int g_refs = 0;

/// 和 g_logger 分开存一份，`logEnabled` 才能不加锁。它只用于"要不要费劲拼
/// 这个字符串"的粗筛，和真实级别之间短暂不一致没有后果。
std::atomic<int> g_level{static_cast<int>(LogLevel::Off)};

spdlog::level::level_enum toSpdlog(LogLevel level) {
  switch (level) {
    case LogLevel::Trace: return spdlog::level::trace;
    case LogLevel::Debug: return spdlog::level::debug;
    case LogLevel::Info: return spdlog::level::info;
    case LogLevel::Warn: return spdlog::level::warn;
    case LogLevel::Error: return spdlog::level::err;
    case LogLevel::Off: return spdlog::level::off;
  }
  return spdlog::level::info;
}

/// spdlog 的文件名类型随 `SPDLOG_WCHAR_FILENAMES` 变。开着的时候（Windows
/// 上我们就是这么编的，见 core/CMakeLists.txt）必须给宽串——否则 spdlog 走
/// `fopen`，在中文用户名的 `%APPDATA%` 下会按 ANSI 代码页解释 UTF-8 字节，
/// 日志文件建不出来。
spdlog::filename_t toFilename(const fs::path& p) {
#ifdef SPDLOG_WCHAR_FILENAMES
  return p.wstring();
#else
  return p.string();
#endif
}

} // namespace

LogLevel parseLogLevel(std::string_view name, LogLevel fallback) {
  std::string lowered;
  lowered.reserve(name.size());
  for (char c : name) lowered += (c >= 'A' && c <= 'Z') ? static_cast<char>(c - 'A' + 'a') : c;

  if (lowered == "trace") return LogLevel::Trace;
  if (lowered == "debug") return LogLevel::Debug;
  if (lowered == "info") return LogLevel::Info;
  if (lowered == "warn" || lowered == "warning") return LogLevel::Warn;
  if (lowered == "error" || lowered == "err") return LogLevel::Error;
  if (lowered == "off" || lowered == "none") return LogLevel::Off;
  return fallback;
}

std::string_view logLevelName(LogLevel level) {
  switch (level) {
    case LogLevel::Trace: return "trace";
    case LogLevel::Debug: return "debug";
    case LogLevel::Info: return "info";
    case LogLevel::Warn: return "warn";
    case LogLevel::Error: return "error";
    case LogLevel::Off: return "off";
  }
  return "info";
}

bool initLogging(const LogConfig& config) {
  std::lock_guard<std::mutex> lock(g_mutex);
  ++g_refs;

  std::vector<spdlog::sink_ptr> sinks;
  fs::path file;

  if (!config.dir.empty()) {
    std::error_code ec;
    fs::create_directories(config.dir, ec);
    file = config.dir / (config.stem + ".log");
    try {
      // 轮转的**依据是文件大小**，不是 §8.1 画的 `yinxia-YYYYMMDD.log`：
      // 按日期切分没法保证"总共只占 10MB"，而扫一万首歌的那一天能写出几百兆。
      // 保住磁盘上限比保住文件名里那个日期重要，时间戳在每一行里都有。
      auto sink = std::make_shared<spdlog::sinks::rotating_file_sink_mt>(
          toFilename(file), config.maxFileBytes, config.maxFiles);
      sink->set_pattern("[%Y-%m-%d %H:%M:%S.%e] [%l] [%t] %v");
      sinks.push_back(std::move(sink));
    } catch (const std::exception&) {
      // 目录只读、盘满、路径非法……都不该让核心起不来。
      file.clear();
    }
  }

  if (config.toStderr) {
    auto sink = std::make_shared<spdlog::sinks::stderr_color_sink_mt>();
    sink->set_pattern("[%H:%M:%S.%e] [%^%l%$] %v");
    sinks.push_back(std::move(sink));
  }

  if (sinks.empty()) {
    // 没装上就不占一层引用：调用方拿到 false 不会配对调 shutdownLogging。
    // 别的 ctx 装着的 logger 也别动——这次失败和它无关。
    --g_refs;
    if (g_refs == 0) {
      g_logger.reset();
      g_file.clear();
      g_level.store(static_cast<int>(LogLevel::Off));
    }
    return false;
  }

  auto logger = std::make_shared<spdlog::logger>("yinxia", sinks.begin(), sinks.end());
  logger->set_level(toSpdlog(config.level));
  // 每条都 flush。日志量低（不在热路径上），而日志最有价值的时刻恰恰是进程
  // 没能正常退出的时候——那时缓冲区里的内容就是最想看的那几行。
  logger->flush_on(spdlog::level::trace);

  g_logger = std::move(logger);
  g_file = std::move(file);
  g_level.store(static_cast<int>(config.level));
  return true;
}

void shutdownLogging() {
  std::shared_ptr<spdlog::logger> doomed;
  {
    std::lock_guard<std::mutex> lock(g_mutex);
    if (g_refs == 0) return;
    if (--g_refs > 0) return;
    // 搬到锁外面再析构：sink 的析构要关文件，没必要攥着锁等 IO。
    doomed = std::move(g_logger);
    g_logger.reset();
    g_file.clear();
    g_level.store(static_cast<int>(LogLevel::Off));
  }
  if (doomed) doomed->flush();
}

void setLogLevel(LogLevel level) {
  std::lock_guard<std::mutex> lock(g_mutex);
  if (!g_logger) return;
  g_logger->set_level(toSpdlog(level));
  g_level.store(static_cast<int>(level));
}

LogLevel logLevel() { return static_cast<LogLevel>(g_level.load()); }

fs::path logFilePath() {
  std::lock_guard<std::mutex> lock(g_mutex);
  return g_file;
}

bool logEnabled(LogLevel level) {
  const int current = g_level.load();
  if (current == static_cast<int>(LogLevel::Off)) return false;
  return static_cast<int>(level) >= current;
}

void logMessage(LogLevel level, std::string_view message) {
  if (level == LogLevel::Off) return;
  std::shared_ptr<spdlog::logger> logger;
  {
    std::lock_guard<std::mutex> lock(g_mutex);
    logger = g_logger;
  }
  if (!logger) return; // 没装日志 = 空操作（见头文件的第 2 条）
  // 显式转成 spdlog 的 string_view 重载，**不要**让它走模板那条路：那条会
  // 把 message 当格式串，一个文件名里的 `{}` 就能让 fmt 抛出来。
  logger->log(toSpdlog(level), spdlog::string_view_t(message.data(), message.size()));
}

} // namespace yinxia::util
