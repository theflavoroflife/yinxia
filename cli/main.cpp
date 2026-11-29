// yinxia-convert 入口。完整的命令行契约见 docs/transcode.md §2，
// 实现（参数解析、任务编排、NDJSON 输出）落在 core/src/transcode/（design.md §14.7），
// 本文件只负责进程入口与退出码映射（transcode.md §2.3）。
#include <cstdio>
#include <iostream>

#include "transcode/job_runner.h"
#include "transcode/options.h"

namespace {

constexpr const char* kVersion = "0.1.0-dev";

void printHelp() {
  // 帮助走 stdout：`yinxia-convert --help | less` 是正常用法。
  std::puts("yinxia-convert [选项] <输入路径...>");
  std::puts("");
  std::puts("  -o, --out <dir>        输出目录（默认 <输入目录同级>/<目录名>_<format>）");
  std::puts("  -f, --format <fmt>     flac | mp3 | aac（默认 flac）");
  std::puts("  -q, --quality <q>      320k | 256k | 192k | vbr0");
  std::puts("      --flac-level <n>   0–8（默认 8）");
  std::puts("      --sample-rate <hz> 重采样（默认保持原值）");
  std::puts("      --bit-depth <n>    16 | 24（默认保持原值，仅 flac）");
  std::puts("      --structure <s>    flat | artist-album（默认 flat）");
  std::puts("      --preset <p>       standard | walkman | compat");
  std::puts("      --overwrite        覆盖已存在的输出");
  std::puts("      --skip-existing    目标存在则跳过（默认）");
  std::puts("  -j, --jobs <n>         并行数（默认 CPU/2）");
  std::puts("      --dry-run          只列计划，不写文件");
  std::puts("      --json             NDJSON 输出，供程序解析");
  std::puts("      --ffmpeg <path>    指定 ffmpeg（默认自动查找）");
  std::puts("      --version          版本");
  std::puts("  -h, --help             本帮助");
  std::puts("");
  std::puts("退出码：0 全部成功 / 1 部分失败 / 2 参数错误 / 3 输入不可读 / 4 ffmpeg 未找到");
}

} // namespace

int main(int argc, char** argv) {
  auto parsed = yinxia::transcode::parseArgs(argc, argv);

  switch (parsed.action) {
    case yinxia::transcode::ParseAction::Help:
      printHelp();
      return 0;
    case yinxia::transcode::ParseAction::Version:
      std::puts(kVersion);
      return 0;
    case yinxia::transcode::ParseAction::Run:
      break;
  }

  if (!parsed.ok()) {
    // 参数错误走 stderr，这样 `--json` 的消费者不会在 stdout 上读到非 JSON 行
    // （transcode.md §3）。
    std::cerr << parsed.error << "\n";
    std::cerr << "用 --help 看完整用法。\n";
    return 2; // §2.3
  }

  auto result = yinxia::transcode::run(parsed.options, std::cout, std::cerr);
  return result.exitCode;
}
