// 起一个子进程、把它的 stdout/stderr 收回来。转码模块唯一需要的外部能力。
//
// 为什么不用 `system()` / `popen()`：
//   - 它们都要经过 shell，于是路径里的空格、引号、`&`、中文全都成了雷区，
//     而 transcode.md §5 明写了"所有路径支持中文与空格"；
//   - popen 只能拿一路输出，而我们需要 stderr（ffmpeg 的错误信息就在那儿，
//     `error.message` 直接用它）同时又不能让它污染 stdout 的 NDJSON；
//   - Windows 上 popen 会闪一个控制台窗口，GUI 调用时很难看。
// 所以这里直接用 CreateProcessW / fork+execv。
#pragma once

#include <string>
#include <vector>

namespace yinxia::transcode {

struct ProcessResult {
  /// 进程有没有真的起来。false 时 [exitCode] 没有意义——通常是可执行文件
  /// 不存在，调用方该按 §2.3 返回退出码 4，而不是"转换失败"。
  bool launched = false;
  int exitCode = -1;
  std::string out;
  std::string err;

  bool ok() const { return launched && exitCode == 0; }
};

/// 同步执行 `exe args...` 并等它结束。
///
/// [args] 不含 exe 本身。子进程的 stdin 接到空设备：ffmpeg 即使给了
/// `-nostdin` 也值得再保一道，批量跑时被子进程吃掉 stdin 的表现是整个程序
/// 莫名其妙卡住，排查成本极高。
///
/// stdout 和 stderr 分别用一个线程读。单线程轮流读会死锁：ffmpeg 往 stderr
/// 写满了管道缓冲区而我们正阻塞在 stdout 上，两边就一起停住了。
ProcessResult runProcess(const std::string& exe, const std::vector<std::string>& args);

#ifdef _WIN32
/// 按 MSVC 运行时的规则给一个参数加引号。公开出来只为了能单测——
/// 这段规则（反斜杠只在引号前才需要翻倍）是出了名的反直觉，而写错的表现是
/// 路径末尾带反斜杠的目录名会把后面的参数一起吞掉。
std::string quoteWindowsArg(const std::string& arg);
#endif

} // namespace yinxia::transcode
