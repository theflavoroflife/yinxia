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
#include <algorithm>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <fstream>
#include <sstream>
#include <string>
#include <vector>

namespace {

std::string valueAfter(const std::vector<std::string>& args, const std::string& flag) {
  for (size_t i = 0; i + 1 < args.size(); ++i) {
    if (args[i] == flag) return args[i + 1];
  }
  return {};
}

} // namespace

int main(int argc, char** argv) {
  std::vector<std::string> args(argv + 1, argv + argc);

  const bool probeMode =
      std::find(args.begin(), args.end(), std::string("-print_format")) != args.end();

  const std::string input = valueAfter(args, "-i");

  if (probeMode) {
    std::ifstream in(input, std::ios::binary);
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

  std::ofstream out(output, std::ios::binary | std::ios::trunc);
  if (!out) {
    std::fputs("fake-ffmpeg: Permission denied\n", stderr);
    return 1;
  }
  const std::string chunk(bytes, 'A');
  out.write(chunk.data(), static_cast<std::streamsize>(chunk.size()));
  return out ? 0 : 1;
}
