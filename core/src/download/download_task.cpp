#include "download/download_task.h"

#include <algorithm>
#include <fstream>
#include <mutex>
#include <system_error>

#include "util/fs_name.h"
#include "util/paths.h"
#include "util/sha256.h"

namespace fs = std::filesystem;

namespace yinxia::download {

void describeHttpStatus(int status, std::string& code, std::string& message) {
  const std::string n = std::to_string(status);
  if (status == 404 || status == 410) {
    code = "not_found";
    message = "服务器说这个文件不存在（HTTP " + n + "）：曲源的链接可能已经失效";
    return;
  }
  if (status == 401 || status == 403) {
    code = "network";
    message = "服务器拒绝了这次下载（HTTP " + n + "）：可能需要登录，或该曲源限制了地区";
    return;
  }
  if (status == 429) {
    code = "network";
    message = "请求过于频繁（HTTP 429）：稍后重试";
    return;
  }
  if (status >= 500) {
    code = "network";
    message = "服务器出错（HTTP " + n + "）：稍后重试";
    return;
  }
  if (status == 0) {
    code = "network";
    message = "没有收到任何响应";
    return;
  }
  code = "network";
  message = "服务器返回了 HTTP " + n;
}

namespace {

/// 一次 HTTP 尝试的全部可变状态。拆出来是因为 416 要整个重来一次
/// （见 runTask 末尾），两次尝试之间不能共享任何东西。
struct Attempt {
  // 入参
  HttpClient* http = nullptr;
  const TaskSpec* spec = nullptr;
  const TaskHooks* hooks = nullptr;
  int64_t startFrom = 0;

  // 过程状态
  std::ofstream file;
  util::Sha256 hasher;
  bool hashing = false;
  int64_t bytesDone = 0;
  int64_t total = -1;
  bool resumed = false;
  bool stoppedByUser = false;

  // 终态
  std::string errorCode;
  std::string errorMessage;
  int status = 0;

  bool openFile(bool append) {
    file.close();
    file.clear();
    // 打开要走长路径形式（util/paths 的用法约定）：下载的落盘路径是
    // `<dataDir>/downloads/<艺术家>/<专辑>/<标题>.flac`，超 260 很现实。
    // 错误消息里仍用原始形式——用户不该看见 `\\?\`。
    file.open(util::win32Extended(spec->tempPath),
              std::ios::binary | (append ? std::ios::app : std::ios::trunc));
    if (!file) {
      errorCode = "io_error";
      errorMessage = "无法写入临时文件：" + spec->tempPath.string();
      return false;
    }
    return true;
  }

  /// 已经下过的那一段也得喂给摘要算法，否则续传回来的 SHA-256 必然对不上。
  /// 只在真要校验时才读——否则白白多读一遍几十 MB。
  bool rehashExisting() {
    if (spec->sha256.empty() || startFrom == 0) return true;
    std::ifstream in(util::win32Extended(spec->tempPath), std::ios::binary);
    if (!in) {
      errorCode = "io_error";
      errorMessage = "无法读取已下载的部分：" + spec->tempPath.string();
      return false;
    }
    std::string buf(64 * 1024, '\0');
    int64_t remaining = startFrom;
    while (remaining > 0 && in) {
      in.read(buf.data(), std::min<int64_t>(remaining, static_cast<int64_t>(buf.size())));
      const auto got = in.gcount();
      if (got <= 0) break;
      hasher.update(buf.data(), static_cast<size_t>(got));
      remaining -= got;
    }
    hashing = true;
    return true;
  }

  bool onHeaders(const HttpHeaders& headers) {
    status = headers.status;
    if (status == 206) {
      resumed = true;
      // 206 的 Content-Length 是**剩余**字节数。
      total = headers.contentLength < 0 ? -1 : startFrom + headers.contentLength;
    } else if (status == 200) {
      if (startFrom > 0) {
        // 服务端不认 Range，又把整个文件发了回来（§6.5）。已下的部分只能丢，
        // 否则会拼出一个前半段重复的坏文件。
        if (!openFile(/*append=*/false)) return false;
        bytesDone = 0;
        hasher = util::Sha256{};
      }
      resumed = false;
      total = headers.contentLength;
    } else {
      // 4xx/5xx 的响应体是一页 HTML 错误信息，绝不能写进音频文件里。
      describeHttpStatus(status, errorCode, errorMessage);
      return false;
    }
    if (total >= 0 && hooks->onTotal) hooks->onTotal(total);
    return true;
  }

  bool onData(const char* data, size_t n) {
    file.write(data, static_cast<std::streamsize>(n));
    if (!file) {
      errorCode = "io_error";
      errorMessage = "写入临时文件失败（磁盘已满？）：" + spec->tempPath.string();
      return false;
    }
    if (!spec->sha256.empty()) {
      hasher.update(data, n);
      hashing = true;
    }
    bytesDone += static_cast<int64_t>(n);
    if (hooks->onProgress) hooks->onProgress(bytesDone);
    return !checkStop();
  }

  /// onData 收完一块之后看一眼，HttpSink::shouldAbort 在连接空闲时也来问。
  bool checkStop() {
    if (hooks->shouldStop && hooks->shouldStop()) {
      stoppedByUser = true;
      return true;
    }
    return false;
  }
};

/// 两个 worker 同时下同名的歌（同一张专辑里的两版 "Intro"）时，uniquePath
/// 探存在和 rename 之间有个缝：两边都探到 "Intro.mp3" 不存在，后 rename 的
/// 那个（Windows 上 rename 带 REPLACE_EXISTING）把先落地的覆盖掉。落盘这一步
/// 很短，进程内串行化就够了——同一目录不会有别的进程按这套规则往里写。
std::mutex& finalizeMutex() {
  static std::mutex m;
  return m;
}

/// 把 `.part` 搬到最终位置。跨分区时 rename 会失败（EXDEV），退回复制 + 删除。
bool finalize(const TaskSpec& spec, fs::path& outPath, std::string& code,
              std::string& message) {
  std::error_code ec;
  util::createDirs(spec.finalPath.parent_path(), ec);
  if (ec) {
    code = "io_error";
    message = "无法创建目标目录：" + spec.finalPath.parent_path().string();
    return false;
  }

  std::lock_guard<std::mutex> lock(finalizeMutex());
  // uniquePath 内部已按长路径形式探存在（fs_name.cpp），这里返回的是普通形式。
  const fs::path target = util::uniquePath(spec.finalPath);
  fs::rename(util::win32Extended(spec.tempPath), util::win32Extended(target), ec);
  if (ec) {
    std::error_code copyEc;
    // 不覆盖：target 是 uniquePath 刚挑的空位，真撞上已有文件说明别处在写，
    // 宁可这次失败也不能把别人的文件换掉。
    fs::copy_file(util::win32Extended(spec.tempPath), util::win32Extended(target),
                  fs::copy_options::none, copyEc);
    if (copyEc) {
      code = "io_error";
      message = "无法移动到目标位置：" + target.string() + "（" + ec.message() + "）";
      return false;
    }
    fs::remove(util::win32Extended(spec.tempPath), copyEc); // 复制成功后删不掉原件只是留下垃圾，不算失败
  }
  outPath = target;
  return true;
}

} // namespace

TaskResult runTask(HttpClient& http, const TaskSpec& spec, const TaskHooks& hooks) {
  TaskResult result;

  std::error_code ec;
  // 建目录走 util::createDirs：libstdc++ 的 create_directories 在前缀路径上
  // 死循环（见 paths.h），得逐层建。
  util::createDirs(spec.tempPath.parent_path(), ec);
  if (ec) {
    result.errorCode = "io_error";
    result.errorMessage = "无法创建临时目录：" + spec.tempPath.parent_path().string();
    return result;
  }

  // 两次尝试：第二次只在服务端用 416 拒绝了我们的续传偏移时才发生
  // （`.part` 比服务器上的文件还大——源换了内容，或者上次写坏了）。
  int64_t startFrom = fs::exists(util::win32Extended(spec.tempPath), ec)
                          ? static_cast<int64_t>(fs::file_size(
                                util::win32Extended(spec.tempPath), ec))
                          : 0;
  if (ec) startFrom = 0;

  for (int round = 0; round < 2; ++round) {
    Attempt attempt;
    attempt.http = &http;
    attempt.spec = &spec;
    attempt.hooks = &hooks;
    attempt.startFrom = startFrom;
    attempt.bytesDone = startFrom;

    if (!attempt.openFile(/*append=*/startFrom > 0)) {
      result.errorCode = attempt.errorCode;
      result.errorMessage = attempt.errorMessage;
      return result;
    }
    if (!attempt.rehashExisting()) {
      result.errorCode = attempt.errorCode;
      result.errorMessage = attempt.errorMessage;
      return result;
    }

    HttpRequest request;
    request.url = spec.url;
    request.rangeFrom = startFrom;
    request.maxBytesPerSecond = spec.maxBytesPerSecond;
    request.userAgent = spec.userAgent;
    request.extraHeaders = spec.extraHeaders;

    HttpSink sink;
    sink.onHeaders = [&attempt](const HttpHeaders& h) { return attempt.onHeaders(h); };
    sink.onData = [&attempt](const char* d, size_t n) { return attempt.onData(d, n); };
    sink.shouldAbort = [&attempt] { return attempt.checkStop(); };

    const HttpResult http_result = http.fetch(request, sink);
    attempt.file.flush();
    attempt.file.close();

    result.bytesDone = attempt.bytesDone;
    result.total = attempt.total >= 0 ? attempt.total : spec.expectedTotal;
    result.resumed = attempt.resumed;

    if (attempt.stoppedByUser) {
      result.outcome = TaskOutcome::Stopped;
      return result;
    }
    if (!attempt.errorCode.empty()) {
      // 416 + 之前有残留 = 我们的偏移不对，把 `.part` 丢掉从头来一次。
      if (attempt.status == 416 && startFrom > 0 && round == 0) {
        fs::remove(util::win32Extended(spec.tempPath), ec);
        startFrom = 0;
        continue;
      }
      result.errorCode = attempt.errorCode;
      result.errorMessage = attempt.errorMessage;
      return result;
    }
    if (!http_result.errorCode.empty()) {
      result.errorCode = http_result.errorCode;
      result.errorMessage = http_result.errorMessage;
      return result;
    }
    if (http_result.cancelled) {
      // onHeaders/onData 都没表态却被中止了——只能是实现内部的问题。
      result.errorCode = "internal";
      result.errorMessage = "传输被意外中止";
      return result;
    }
    if (attempt.file.fail()) {
      result.errorCode = "io_error";
      result.errorMessage = "无法写完下载暂存文件";
      return result;
    }

    // 大小校验（§6.5）。总长未知时跳过——chunked 传输下没有可比的数字，
    // 硬拿曲源元数据里的 expectedTotal 去比会把正常的下载判成失败。
    if (attempt.total >= 0 && attempt.bytesDone != attempt.total) {
      result.errorCode = "network";
      result.errorMessage = "传输不完整：收到 " + std::to_string(attempt.bytesDone) +
                            " 字节，应为 " + std::to_string(attempt.total);
      return result;
    }

    if (!spec.sha256.empty()) {
      const std::string actual = attempt.hashing ? attempt.hasher.finishHex()
                                                 : util::Sha256{}.finishHex();
      if (actual != spec.sha256) {
        // 文件留着也没用，而且留着下次还会被当成"可续传的部分"。
        fs::remove(util::win32Extended(spec.tempPath), ec);
        result.errorCode = "network";
        result.errorMessage = "校验失败：文件内容与曲源给出的 SHA-256 不符";
        return result;
      }
    }

    if (!finalize(spec, result.path, result.errorCode, result.errorMessage)) {
      return result;
    }
    result.outcome = TaskOutcome::Done;
    return result;
  }

  result.errorCode = "internal";
  result.errorMessage = "重试次数用尽";
  return result;
}

} // namespace yinxia::download
