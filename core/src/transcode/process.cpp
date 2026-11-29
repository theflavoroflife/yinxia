#include "process.h"

#include <thread>

#ifdef _WIN32
#include <windows.h>
#else
#include <fcntl.h>
#include <sys/wait.h>
#include <unistd.h>

#include <cerrno>
#include <csignal>
#include <cstdlib>
#include <vector>
#endif

namespace yinxia::transcode {
namespace {

#ifdef _WIN32

std::wstring toWide(const std::string& utf8) {
  if (utf8.empty()) return {};
  const int n = ::MultiByteToWideChar(CP_UTF8, 0, utf8.data(), static_cast<int>(utf8.size()),
                                      nullptr, 0);
  if (n <= 0) return {};
  std::wstring w(static_cast<size_t>(n), L'\0');
  ::MultiByteToWideChar(CP_UTF8, 0, utf8.data(), static_cast<int>(utf8.size()), w.data(), n);
  return w;
}

std::string fromConsoleBytes(const std::string& raw) {
  // ffmpeg 的输出可能是 UTF-8，也可能是控制台代码页（取决于它怎么编译的）。
  // 我们原样留着：错误信息会进 NDJSON 的 message 字段，哪怕偶尔乱码，
  // 也好过在这儿猜错编码把整行 JSON 弄成非法 UTF-8。
  return raw;
}

/// 把一个管道读到底。进程退出前不会返回。
std::string drain(HANDLE h) {
  std::string out;
  char buf[4096];
  DWORD n = 0;
  while (::ReadFile(h, buf, sizeof(buf), &n, nullptr) && n > 0) {
    out.append(buf, n);
  }
  return out;
}

struct Pipe {
  HANDLE read = nullptr;
  HANDLE write = nullptr;

  bool create() {
    SECURITY_ATTRIBUTES sa{};
    sa.nLength = sizeof(sa);
    sa.bInheritHandle = TRUE;
    if (!::CreatePipe(&read, &write, &sa, 0)) return false;
    // 读端不能被子进程继承，否则子进程退出后管道还"开着"，drain 永远读不到 EOF。
    ::SetHandleInformation(read, HANDLE_FLAG_INHERIT, 0);
    return true;
  }

  ~Pipe() {
    if (read) ::CloseHandle(read);
    if (write) ::CloseHandle(write);
  }

  void closeWrite() {
    if (write) {
      ::CloseHandle(write);
      write = nullptr;
    }
  }
};

#endif // _WIN32

} // namespace

#ifdef _WIN32

std::string quoteWindowsArg(const std::string& arg) {
  // 规则来自 MSVC 运行时的 argv 解析：引号前的反斜杠要翻倍，别处的不用。
  // 空参数必须写成 ""，否则会整个消失。
  const bool needsQuote =
      arg.empty() || arg.find_first_of(" \t\n\v\"") != std::string::npos;
  if (!needsQuote) return arg;

  std::string out;
  out += '"';
  size_t backslashes = 0;
  for (char c : arg) {
    if (c == '\\') {
      ++backslashes;
      continue;
    }
    if (c == '"') {
      // 这些反斜杠后面跟着引号，要翻倍，再加一个转义掉引号本身。
      out.append(backslashes * 2 + 1, '\\');
      backslashes = 0;
      out += '"';
      continue;
    }
    out.append(backslashes, '\\');
    backslashes = 0;
    out += c;
  }
  // 结尾的反斜杠挨着我们即将写出的收尾引号，同样要翻倍——
  // 少了这一步，`-o "D:\Music\"` 里的收尾引号会被当成普通字符，
  // 后面所有参数都被卷进这一个参数里。
  out.append(backslashes * 2, '\\');
  out += '"';
  return out;
}

ProcessResult runProcess(const std::string& exe, const std::vector<std::string>& args) {
  ProcessResult result;

  Pipe outPipe;
  Pipe errPipe;
  if (!outPipe.create() || !errPipe.create()) return result;

  // stdin 接空设备。见头文件里的理由。
  HANDLE devNull = ::CreateFileW(L"NUL", GENERIC_READ, FILE_SHARE_READ | FILE_SHARE_WRITE, nullptr,
                                 OPEN_EXISTING, 0, nullptr);
  if (devNull != INVALID_HANDLE_VALUE) {
    ::SetHandleInformation(devNull, HANDLE_FLAG_INHERIT, HANDLE_FLAG_INHERIT);
  }

  // 命令行里的 exe 路径一律用反斜杠。这不是美观问题：有些程序（cmd.exe 就是
  // 一个）会自己重新扫描整条命令行找 `/x` 形式的开关，`C:/Windows/System32/
  // cmd.exe` 里的 `/Windows` 就被当成了非法开关，表现是进程起来了、立刻以
  // 退出码 1 死掉、什么都没干。lpApplicationName 那一份不受影响，正斜杠没问题。
  std::string exeForCmdline = exe;
  for (char& c : exeForCmdline) {
    if (c == '/') c = '\\';
  }

  std::string cmdline = quoteWindowsArg(exeForCmdline);
  for (const auto& a : args) {
    cmdline += ' ';
    cmdline += quoteWindowsArg(a);
  }
  std::wstring wideCmd = toWide(cmdline);
  std::wstring wideExe = toWide(exe);

  STARTUPINFOW si{};
  si.cb = sizeof(si);
  si.dwFlags = STARTF_USESTDHANDLES;
  si.hStdInput = devNull == INVALID_HANDLE_VALUE ? nullptr : devNull;
  si.hStdOutput = outPipe.write;
  si.hStdError = errPipe.write;

  PROCESS_INFORMATION pi{};
  // CREATE_NO_WINDOW：GUI 里点一下"转换"不该闪出一排黑窗口。
  const BOOL ok = ::CreateProcessW(wideExe.empty() ? nullptr : wideExe.c_str(), wideCmd.data(),
                                   nullptr, nullptr, TRUE, CREATE_NO_WINDOW, nullptr, nullptr, &si,
                                   &pi);

  if (devNull != INVALID_HANDLE_VALUE) ::CloseHandle(devNull);
  if (!ok) return result;

  // 父进程必须关掉自己这一端的写句柄，否则管道永远不会 EOF。
  outPipe.closeWrite();
  errPipe.closeWrite();

  std::string outText;
  std::string errText;
  std::thread outReader([&] { outText = drain(outPipe.read); });
  std::thread errReader([&] { errText = drain(errPipe.read); });
  outReader.join();
  errReader.join();

  ::WaitForSingleObject(pi.hProcess, INFINITE);
  DWORD code = 0;
  ::GetExitCodeProcess(pi.hProcess, &code);
  ::CloseHandle(pi.hProcess);
  ::CloseHandle(pi.hThread);

  result.launched = true;
  result.exitCode = static_cast<int>(code);
  result.out = fromConsoleBytes(outText);
  result.err = fromConsoleBytes(errText);
  return result;
}

#else // POSIX

namespace {

std::string drainFd(int fd) {
  std::string out;
  char buf[4096];
  ssize_t n = 0;
  while ((n = ::read(fd, buf, sizeof(buf))) != 0) {
    if (n < 0) {
      if (errno == EINTR) continue;
      break;
    }
    out.append(buf, static_cast<size_t>(n));
  }
  return out;
}

} // namespace

ProcessResult runProcess(const std::string& exe, const std::vector<std::string>& args) {
  ProcessResult result;

  int outFds[2];
  int errFds[2];
  if (::pipe(outFds) != 0) return result;
  if (::pipe(errFds) != 0) {
    ::close(outFds[0]);
    ::close(outFds[1]);
    return result;
  }

  const pid_t pid = ::fork();
  if (pid < 0) {
    ::close(outFds[0]);
    ::close(outFds[1]);
    ::close(errFds[0]);
    ::close(errFds[1]);
    return result;
  }

  if (pid == 0) {
    // —— 子进程。这里只能调异步信号安全的函数，所以全是裸系统调用 ——
    ::dup2(outFds[1], STDOUT_FILENO);
    ::dup2(errFds[1], STDERR_FILENO);
    const int devNull = ::open("/dev/null", O_RDONLY);
    if (devNull >= 0) {
      ::dup2(devNull, STDIN_FILENO);
      ::close(devNull);
    }
    ::close(outFds[0]);
    ::close(outFds[1]);
    ::close(errFds[0]);
    ::close(errFds[1]);

    std::vector<char*> argv;
    argv.reserve(args.size() + 2);
    argv.push_back(const_cast<char*>(exe.c_str()));
    for (const auto& a : args) argv.push_back(const_cast<char*>(a.c_str()));
    argv.push_back(nullptr);
    ::execv(exe.c_str(), argv.data());
    // execv 回来了就是失败了。用 _exit 而不是 exit：后者会跑父进程注册的
    // atexit 钩子，在 fork 出来的半个进程里跑那些东西什么都可能发生。
    ::_exit(127);
  }

  ::close(outFds[1]);
  ::close(errFds[1]);

  std::string outText;
  std::string errText;
  std::thread outReader([&] { outText = drainFd(outFds[0]); });
  std::thread errReader([&] { errText = drainFd(errFds[0]); });
  outReader.join();
  errReader.join();
  ::close(outFds[0]);
  ::close(errFds[0]);

  int status = 0;
  while (::waitpid(pid, &status, 0) < 0 && errno == EINTR) {
  }

  result.launched = true;
  if (WIFEXITED(status)) {
    result.exitCode = WEXITSTATUS(status);
    // execv 失败时我们约定的 127。进程"起来了"但没变成目标程序，
    // 对调用方来说等同于没起来。
    if (result.exitCode == 127 && outText.empty() && errText.empty()) {
      result.launched = false;
    }
  } else if (WIFSIGNALED(status)) {
    result.exitCode = 128 + WTERMSIG(status);
  }
  result.out = std::move(outText);
  result.err = std::move(errText);
  return result;
}

#endif // _WIN32

} // namespace yinxia::transcode
