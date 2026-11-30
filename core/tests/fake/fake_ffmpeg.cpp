// 假的 ffmpeg / ffprobe。job_runner 的端到端用例需要一个"外部进程"，
// 但开发机和 CI 上都不保证有 ffmpeg，而且真跑编码一首歌要几百毫秒。
//
// 同一份源码编译成两个可执行文件（ffmpeg / ffprobe），放在构建树里一个
// 专门的目录下——ffprobeFor() 就是靠"同目录下的同名兄弟"找到它的，
// 这条规则本身也因此被顺带验证了。
//
// 约定（只为测试服务，不是真 ffmpeg 的行为）：
//   - 带 `-print_format` 就是探测模式：把 `-i` 指的那个文件的内容原样打出来。
//     于是用例只要把一段 ffprobe JSON 写进"音频文件"里，就能构造任意的
//     采样率/编解码/标签组合。
//   - 否则是编码模式：往最后一个参数指的路径写几个字节。输入路径里带
//     `fail` 就模拟一次解码失败（非零退出 + stderr 一行错误）。
//
// Windows 上参数和文件路径都要走宽字符：`main(char** argv)` 拿到的是按
// 系统 ANSI 代码页转换过的命令行，`std::ofstream(std::string)` 也按 ANSI
// 解释路径——zh-CN（936）上中文碰巧能过，en-US（1252，GitHub Actions 的
// runner）上中文全变 `?`，标签生成的「林海/琵琶相」目录就写不出来
// （2026-11-30 CI 首跑踩的）。真 ffmpeg 用的是宽命令行，没有这个问题，
// 替身得和它一样。内部一律当 UTF-8 处理，开文件时再转回宽路径。
#include <algorithm>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <filesystem>
#include <fstream>
#include <sstream>
#include <string>
#include <vector>

#ifdef _WIN32
#include <windows.h>
#include <shellapi.h>
#endif

namespace {

std::string valueAfter(const std::vector<std::string>& args, const std::string& flag) {
  for (size_t i = 0; i + 1 < args.size(); ++i) {
    if (args[i] == flag) return args[i + 1];
  }
  return {};
}

/// 命令行参数（不含程序名），统一成 UTF-8。
std::vector<std::string> utf8Args(int argc, char** argv) {
#ifdef _WIN32
  (void)argc;
  (void)argv;
  int n = 0;
  LPWSTR* wargv = ::CommandLineToArgvW(::GetCommandLineW(), &n);
  std::vector<std::string> args;
  for (int i = 1; i < n; ++i) {
    const int len = ::WideCharToMultiByte(CP_UTF8, 0, wargv[i], -1, nullptr, 0, nullptr, nullptr);
    std::string s(len > 0 ? len - 1 : 0, '\0');
    if (len > 1) ::WideCharToMultiByte(CP_UTF8, 0, wargv[i], -1, s.data(), len, nullptr, nullptr);
    args.push_back(std::move(s));
  }
  ::LocalFree(wargv);
  return args;
#else
  return {argv + 1, argv + argc};
#endif
}

/// UTF-8 → 文件系统路径（Windows 上转成 UTF-16，不经 ANSI 代码页）。
std::filesystem::path pathOf(const std::string& utf8) {
  return std::filesystem::path(std::u8string(utf8.begin(), utf8.end()));
}

} // namespace

int main(int argc, char** argv) {
  const std::vector<std::string> args = utf8Args(argc, argv);

  const bool probeMode =
      std::find(args.begin(), args.end(), std::string("-print_format")) != args.end();

  const std::string input = valueAfter(args, "-i");

  if (probeMode) {
    std::ifstream in(pathOf(input), std::ios::binary);
    if (!in) {
      std::fputs("fake-ffprobe: no such file\n", stderr);
      return 1;
    }
    std::ostringstream buf;
    buf << in.rdbuf();
    const auto text = buf.str();
    if (text.empty() || text.front() != '{') {
      std::fputs("fake-ffprobe: Invalid data found when processing input\n", stderr);
      return 1;
    }
    std::fwrite(text.data(), 1, text.size(), stdout);
    return 0;
  }

  if (args.empty()) {
    std::fputs("fake-ffmpeg: nothing to do\n", stderr);
    return 1;
  }
  const std::string output = args.back();

  if (input.find("fail") != std::string::npos) {
    std::fputs("fake-ffmpeg: some noise on the first line\n", stderr);
    std::fputs("boom.flac: Invalid data found when processing input\n", stderr);
    return 1;
  }

  // 大小可以从环境变量来，用来构造"输出超过 4 GB"那条用例的小号替身
  // （真造一个 4 GB 文件不现实，那条规则改成在单测里直接验边界）。
  size_t bytes = 1024;
  if (const char* n = std::getenv("YINXIA_FAKE_BYTES"); n && *n) {
    bytes = static_cast<size_t>(std::strtoull(n, nullptr, 10));
  }

  std::ofstream out(pathOf(output), std::ios::binary | std::ios::trunc);
  if (!out) {
    std::fputs("fake-ffmpeg: Permission denied\n", stderr);
    return 1;
  }
  const std::string chunk(bytes, 'A');
  out.write(chunk.data(), static_cast<std::streamsize>(chunk.size()));
  return out ? 0 : 1;
}
