// design.md §8.1 / §14.8 util/log。
//
// 这里测的是三件在真机上才会咬人的事：没装日志时整条链路必须是**静的**（核心
// 是别人进程里的一个库，不能擅自写文件）、日志文件不能无限长大（§8.1 的
// 5×2MB）、以及消息绝不能被当成格式串（一个 `{}` 文件名就能让 fmt 抛出来）。
#include <catch2/catch_test_macros.hpp>

#include <filesystem>
#include <fstream>
#include <sstream>
#include <string>

#include "ffi_test_util.h"
#include "util/log.h"

namespace fs = std::filesystem;
using yinxia::util::initLogging;
using yinxia::util::LogConfig;
using yinxia::util::logEnabled;
using yinxia::util::LogLevel;
using yinxia::util::logFilePath;
using yinxia::util::logLevel;
using yinxia::util::logLevelName;
using yinxia::util::logMessage;
using yinxia::util::parseLogLevel;
using yinxia::util::setLogLevel;
using yinxia::util::shutdownLogging;
using yxtest::TempDir;

namespace {

std::string readAll(const fs::path& p) {
  std::ifstream in(p, std::ios::binary);
  std::ostringstream buf;
  buf << in.rdbuf();
  return buf.str();
}

size_t countLogFiles(const fs::path& dir) {
  size_t n = 0;
  for (const auto& e : fs::directory_iterator(dir)) {
    if (e.path().extension() == ".log") ++n;
  }
  return n;
}

/// 装一份只写文件的日志。所有用例都必须在 TempDir 析构**之前**
/// shutdownLogging——Windows 上目录里还有打开的句柄时删不掉。
LogConfig fileOnly(const TempDir& dir, LogLevel level = LogLevel::Info) {
  LogConfig config;
  config.dir = dir.path / "logs";
  config.level = level;
  config.toStderr = false;
  return config;
}

} // namespace

TEST_CASE("logging stays silent until it is initialised", "[util][log]") {
  // ctest 的几百个用例谁也不开日志，靠的就是这条。
  CHECK(logFilePath().empty());
  CHECK(logLevel() == LogLevel::Off);
  CHECK_FALSE(logEnabled(LogLevel::Error));
  CHECK_NOTHROW(yinxia::util::logWarn("不该有人看见这行"));
  // 多卸几次也不该炸（计数不能变成负数）。
  CHECK_NOTHROW(shutdownLogging());
  CHECK_NOTHROW(shutdownLogging());
}

TEST_CASE("initLogging creates the log file under the given dir", "[util][log]") {
  TempDir dir;
  REQUIRE(initLogging(fileOnly(dir)));

  const auto file = logFilePath();
  CHECK(file.parent_path() == dir.path / "logs");
  CHECK(file.filename() == "yinxia.log");

  yinxia::util::logInfo("\xe6\x89\xab\xe6\x8f\x8f\xe5\xbc\x80\xe5\xa7\x8b"); // 扫描开始
  // flush_on(trace)：不用等进程退出就能读到。
  const auto text = readAll(file);
  CHECK(text.find("\xe6\x89\xab\xe6\x8f\x8f\xe5\xbc\x80\xe5\xa7\x8b") != std::string::npos);
  CHECK(text.find("[info]") != std::string::npos);

  shutdownLogging();
  CHECK(logFilePath().empty());
}

TEST_CASE("the level decides what reaches the file", "[util][log]") {
  TempDir dir;
  REQUIRE(initLogging(fileOnly(dir, LogLevel::Warn)));
  const auto file = logFilePath();

  CHECK_FALSE(logEnabled(LogLevel::Info));
  CHECK(logEnabled(LogLevel::Warn));
  CHECK(logEnabled(LogLevel::Error));

  yinxia::util::logInfo("chatty");
  yinxia::util::logWarn("important");
  const auto text = readAll(file);
  CHECK(text.find("chatty") == std::string::npos);
  CHECK(text.find("important") != std::string::npos);

  shutdownLogging();
}

TEST_CASE("setLogLevel takes effect at runtime", "[util][log]") {
  // §8.2 的设置页改了级别之后不该要求重启。
  TempDir dir;
  REQUIRE(initLogging(fileOnly(dir, LogLevel::Error)));
  const auto file = logFilePath();

  yinxia::util::logDebug("before");
  setLogLevel(LogLevel::Debug);
  CHECK(logLevel() == LogLevel::Debug);
  yinxia::util::logDebug("after");

  const auto text = readAll(file);
  CHECK(text.find("before") == std::string::npos);
  CHECK(text.find("after") != std::string::npos);

  shutdownLogging();
}

TEST_CASE("the log file rotates instead of growing without bound", "[util][log]") {
  // §8.1 的「保留 5 个 × 2 MB」。这里把上限调到几百字节，省得真写 10MB。
  TempDir dir;
  auto config = fileOnly(dir, LogLevel::Trace);
  config.maxFileBytes = 256;
  config.maxFiles = 2;
  REQUIRE(initLogging(config));

  for (int i = 0; i < 60; ++i) {
    yinxia::util::logInfo("行 " + std::to_string(i) + " 的内容，凑够长度好触发轮转");
  }

  const auto logsDir = dir.path / "logs";
  const size_t files = countLogFiles(logsDir);
  // 基础文件 + 最多 maxFiles 个轮转出来的。
  CHECK(files > 1);
  CHECK(files <= config.maxFiles + 1);
  // 总量有上限才是重点：轮转写错的实现会在这里无限涨下去。
  uintmax_t total = 0;
  for (const auto& e : fs::directory_iterator(logsDir)) total += fs::file_size(e.path());
  CHECK(total <= config.maxFileBytes * (config.maxFiles + 2));

  shutdownLogging();
}

TEST_CASE("a log message is never treated as a format string", "[util][log]") {
  // 文件名里带花括号的歌不少（`{Live}` 之类）。走 fmt 的那条重载会在这里抛。
  TempDir dir;
  REQUIRE(initLogging(fileOnly(dir)));
  const auto file = logFilePath();

  CHECK_NOTHROW(yinxia::util::logWarn("打不开 C:/music/{live}/01 {} %s %d.mp3"));
  const auto text = readAll(file);
  CHECK(text.find("C:/music/{live}/01 {} %s %d.mp3") != std::string::npos);

  shutdownLogging();
}

TEST_CASE("initLogging is reference counted", "[util][log]") {
  // 一个进程里开两个 yx_ctx 时，第一个 yx_shutdown 不能把另一个的日志掐掉。
  TempDir dir;
  REQUIRE(initLogging(fileOnly(dir)));
  REQUIRE(initLogging(fileOnly(dir)));

  shutdownLogging();
  CHECK_FALSE(logFilePath().empty()); // 还有一个人在用

  shutdownLogging();
  CHECK(logFilePath().empty());
}

TEST_CASE("initLogging without any sink reports failure", "[util][log]") {
  // 既不写文件也不写 stderr = 没装上。调用方（yx_init）据此决定要不要
  // 在返回里报告日志不可用。
  LogConfig config;
  config.toStderr = false;
  CHECK_FALSE(initLogging(config));
  CHECK(logFilePath().empty());
  shutdownLogging();
}

TEST_CASE("log level names round trip", "[util][log]") {
  for (auto level : {LogLevel::Trace, LogLevel::Debug, LogLevel::Info, LogLevel::Warn,
                     LogLevel::Error, LogLevel::Off}) {
    CHECK(parseLogLevel(logLevelName(level)) == level);
  }
  // 大小写不敏感，而且认得几个常见别名。
  CHECK(parseLogLevel("WARN") == LogLevel::Warn);
  CHECK(parseLogLevel("Warning") == LogLevel::Warn);
  CHECK(parseLogLevel("ERR") == LogLevel::Error);
  CHECK(parseLogLevel("none") == LogLevel::Off);
  // 配置里写错一个词不该让核心起不来，退回默认值。
  CHECK(parseLogLevel("verbose") == LogLevel::Info);
  CHECK(parseLogLevel("", LogLevel::Debug) == LogLevel::Debug);
}
