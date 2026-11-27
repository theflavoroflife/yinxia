// yinxia-convert 入口。完整的命令行契约见 docs/transcode.md §2，
// 实现（参数解析、任务编排、NDJSON 输出）落在 core/src/transcode/（§14.7），
// 本文件只负责进程入口与退出码映射（transcode.md §2.3）。
#include <cstdio>
#include <cstring>

namespace {
constexpr const char* kVersion = "0.1.0-dev";

int printHelp() {
  std::puts("yinxia-convert [选项] <输入路径...>");
  std::puts("");
  std::puts("尚未实现。命令行契约见 docs/transcode.md §2。");
  return 0;
}
} // namespace

int main(int argc, char** argv) {
  for (int i = 1; i < argc; ++i) {
    if (std::strcmp(argv[i], "--version") == 0) {
      std::puts(kVersion);
      return 0;
    }
    if (std::strcmp(argv[i], "--help") == 0 || std::strcmp(argv[i], "-h") == 0) {
      return printHelp();
    }
  }
  // TODO（M8）：接 core/src/transcode/job_runner，按 transcode.md §2.3 返回退出码。
  std::fputs("yinxia-convert: 尚未实现，见 docs/transcode.md\n", stderr);
  return 2; // 参数错误（transcode.md §2.3）
}
