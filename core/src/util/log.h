// design.md §8.1 / §14.8：核心侧的日志出口。
//
// 两条设计约束值得先说清楚：
//
// 1. **spdlog 不出现在这个头文件里。** 和 `tag_reader` 藏 TagLib、`http_client`
//    藏 libcurl 是同一个理由：日志调用散落在每一个模块里，让 spdlog 的头文件
//    跟着扩散到整棵依赖树，换实现（或者在某个平台上去掉它）就会变成一次全仓
//    改动。代价是这里只收 `string_view` 而不是 fmt 的格式化串——调用方自己拼
//    字符串。日志不在热路径上，这点开销无所谓。
//
// 2. **没调用过 initLogging() 时，所有日志函数都是空操作。** 核心是被 `yx_init`
//    装进别人进程里的一个库，不该在没人要求的情况下擅自往谁的磁盘上写文件，
//    也不该往宿主的 stderr 上喷东西。`ctest` 的几百个用例就是靠这条保持安静的
//    ——它们谁也不开日志，于是既没有临时目录里残留的文件句柄，也没有噪声。
#pragma once

#include <cstddef>
#include <filesystem>
#include <string>
#include <string_view>

namespace yinxia::util {

enum class LogLevel { Trace = 0, Debug, Info, Warn, Error, Off };

/// 解析 §8.2 配置里的级别名（大小写不敏感）。认不出来返回 [fallback]——
/// 配置里写错一个级别名不该让核心起不来。
LogLevel parseLogLevel(std::string_view name, LogLevel fallback = LogLevel::Info);

/// 级别的小写名字，和 parseLogLevel 互为逆。
std::string_view logLevelName(LogLevel level);

struct LogConfig {
  /// 日志目录（§8.1 的 `<dataDir>/logs`）。空 = 不写文件。
  std::filesystem::path dir;

  /// 文件名主干。实际文件是 `<stem>.log`，轮转出来的是 `<stem>.1.log`…
  std::string stem = "yinxia";

  LogLevel level = LogLevel::Info;

  /// 同时往 stderr 写一份。默认关：核心跑在 GUI 进程里，stderr 多半没人看，
  /// 而命令行工具（§14.7）有自己的输出格式，不想被日志串行。
  bool toStderr = false;

  /// §8.1 的「保留 5 个 × 2 MB」。
  std::size_t maxFileBytes = 2 * 1024 * 1024;
  std::size_t maxFiles = 5;
};

/// 装上日志。重复调用会**替换**掉上一份配置（旧文件句柄随之关闭）。
///
/// 内部按调用次数计数：一个进程里开了两个 `yx_ctx` 时，第一个 `yx_shutdown`
/// 不该把另一个的日志掐掉。失败（目录建不出来、文件打不开）**不抛异常**，
/// 退化成"没有日志"——为了记日志而让核心起不来是本末倒置。
/// 返回是否真的装上了。
bool initLogging(const LogConfig& config);

/// 拆掉一层。计数归零时真正关闭文件。没 init 过时是空操作。
void shutdownLogging();

/// 运行期调级别（§8.2 的设置项改了之后）。没 init 过时是空操作。
void setLogLevel(LogLevel level);
LogLevel logLevel();

/// 当前正在写的日志文件。没开文件日志时返回空路径。
/// M7 的「日志导出」要靠它找到文件。
std::filesystem::path logFilePath();

/// 这条级别会不会被写出去。拼长字符串之前先问一句。
bool logEnabled(LogLevel level);

void logMessage(LogLevel level, std::string_view message);

inline void logTrace(std::string_view m) { logMessage(LogLevel::Trace, m); }
inline void logDebug(std::string_view m) { logMessage(LogLevel::Debug, m); }
inline void logInfo(std::string_view m) { logMessage(LogLevel::Info, m); }
inline void logWarn(std::string_view m) { logMessage(LogLevel::Warn, m); }
inline void logError(std::string_view m) { logMessage(LogLevel::Error, m); }

} // namespace yinxia::util
