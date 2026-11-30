#include "crash_record.h"

#include <atomic>
#include <chrono>
#include <ctime>
#include <filesystem>
#include <fstream>
#include <iomanip>
#include <sstream>

#include "util/paths.h"

namespace yinxia::core::ffi {

namespace {

// 与 Dart 侧 CrashLog.keep 对齐：两边各 10 份封顶，谁也不刷掉谁。
constexpr int kKeep = 10;

std::string two(int v) {
  std::ostringstream os;
  os << std::setw(2) << std::setfill('0') << v;
  return os.str();
}

bool isCoreCrashName(const std::string& name) {
  // catch 侧手写的 core-<date>-<time>-<NN>.txt；不做严格格式校验——
  // 前缀对了就算自己人，手放的排查文件也有一席之地。
  return name.size() > 5 && name.compare(0, 5, "core-") == 0;
}

} // namespace

void writeCrashRecord(const std::string& dataDir, const std::string& method,
                      const std::string& what) {
  try {
    if (dataDir.empty()) return;
    const auto dir = std::filesystem::path(dataDir) / "crash";
    std::error_code ec;
    // createDirs / listDirectory 而不是 fs::create_directories /
    // directory_iterator：MinGW 的实现对前缀路径一个死循环、一个静默
    // 枚举 CWD（util/paths.h 文件头），崩溃路径不赌。
    if (!yinxia::util::createDirs(dir, ec) && ec) return;
    int coreCount = 0;
    for (const auto& entry : yinxia::util::listDirectory(dir, ec)) {
      if (!entry.isDirectory && isCoreCrashName(entry.name.string())) {
        ++coreCount;
      }
    }
    if (ec) return; // 数不出来就不写：宁缺毋滥。
    if (coreCount >= kKeep) return;

    const auto now = std::chrono::system_clock::now();
    const std::time_t t = std::chrono::system_clock::to_time_t(now);
    // 立即拷走再格式化：std::localtime 给的是静态缓冲，两个线程同时
    // 崩的最坏结果是时间戳串了，崩溃场景里无所谓。
    const std::tm tm = *std::localtime(&t);
    static std::atomic<int> seq{0};
    const std::string name =
        "core-" + std::to_string(tm.tm_year + 1900) + two(tm.tm_mon + 1) +
        two(tm.tm_mday) + "-" + two(tm.tm_hour) + two(tm.tm_min) +
        two(tm.tm_sec) + "-" + two(++seq) + ".txt";

    std::ostringstream iso;
    iso << std::put_time(&tm, "%Y-%m-%dT%H:%M:%S");
    std::ofstream out(yinxia::util::win32Extended(dir / name),
                      std::ios::binary | std::ios::trunc);
    if (!out) return;
    out << "time: " << iso.str() << "\n"
        << "kind: core-uncaught\n"
        << "method: " << method << "\n"
        << "error: " << what << "\n";
  } catch (...) {
    // 见头文件：兜底不能套娃。
  }
}

} // namespace yinxia::core::ffi
