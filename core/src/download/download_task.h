// 单个下载任务的生命周期（design.md §6.5）：续传 → 写 `.part` → 校验 →
// 原子改名。**不碰数据库、不发事件**——那是 download_manager 的事。
//
// 独立成一层的理由和 transcode 的 job_runner 一样：这里全是难凑的边界情况
// （服务端不认 Range、Content-Length 撒谎、下到一半暂停），只有在它不依赖
// 队列、不依赖 sqlite、HTTP 可替换的前提下才测得动。
#pragma once

#include <cstdint>
#include <filesystem>
#include <functional>
#include <string>
#include <utility>
#include <vector>

#include "download/http_client.h"

namespace yinxia::download {

/// 一个任务要下什么、下到哪儿。由 manager 从 `downloads` 表的那一行组装。
struct TaskSpec {
  std::string url;

  /// 最终落盘路径（§6.5 的 `Music/Yinxia/<Artist>/<Album>/<NN> - <Title>.<ext>`）。
  /// 真正改名之前还会再过一次 `util::uniquePath`，所以这里给的是"想要的名字"。
  std::filesystem::path finalPath;

  /// `<finalPath 所在目录>/.yinxia-tmp/<id>.part`。由 manager 拼好传进来，
  /// 这一层不认识任务 id。
  std::filesystem::path tempPath;

  /// 曲源给出的大小，-1 = 未知。它只是**提示**：真正用来校验的是服务端这次
  /// 给的 Content-Length，两者不一致时以服务端为准（曲源的元数据经常过期）。
  int64_t expectedTotal = -1;

  /// 曲源给出的 SHA-256（小写十六进制），空 = 不校验。
  std::string sha256;

  /// 限速，字节/秒。0 = 不限。
  int64_t maxBytesPerSecond = 0;

  std::string userAgent;

  /// 随请求额外带的头（HttpRequest::extraHeaders）。
  std::vector<std::pair<std::string, std::string>> extraHeaders;
};

/// 回调全部在执行这个任务的那条下载线程上跑。
struct TaskHooks {
  /// 拿到（或刷新）文件总大小。续传时给的是**整个文件**的大小，不是剩余量。
  /// 总大小未知时不调。
  std::function<void(int64_t total)> onTotal;

  /// 已经落盘的字节数（含上次续传留下的）。每收到一块就调一次，节流在
  /// manager 那一层做——这里不知道"上一次发事件是什么时候"。
  std::function<void(int64_t bytesDone)> onProgress;

  /// 返回 true 表示立刻停下。暂停和取消在这一层没有区别：都是"别下了，
  /// `.part` 留着"。两者的区别在 manager——取消还会把 `.part` 删掉。
  std::function<bool()> shouldStop;
};

enum class TaskOutcome {
  Done,     ///< 文件已经在 [TaskResult::path]
  Stopped,  ///< shouldStop 说停；`.part` 原样留着，下次可以接着下
  Failed,
};

struct TaskResult {
  TaskOutcome outcome = TaskOutcome::Failed;

  /// 已落盘字节数。Stopped 时它就是下次续传的起点。
  int64_t bytesDone = 0;

  /// 文件总大小，-1 = 到最后也没问出来（chunked 且曲源也没给）。
  int64_t total = -1;

  /// Done 时的最终路径。可能和 [TaskSpec::finalPath] 不同——重名会加 ` (2)`。
  std::filesystem::path path;

  /// 服务端这次是不是真的接受了 Range。false 且请求过续传，说明已下的部分
  /// 被丢掉重来了，UI 该提示一下（§6.5）。
  bool resumed = false;

  /// §4.4 的错误码，空 = 没出错。
  std::string errorCode;
  std::string errorMessage;
};

/// 同步跑完一个任务。[http] 可以被多个线程同时调用（§4.5 的 download ×3）。
TaskResult runTask(HttpClient& http, const TaskSpec& spec, const TaskHooks& hooks);

/// HTTP 状态码 → §4.4 错误码 + 一句人话。公开出来是为了能单测这张映射表：
/// 404 和 403 对用户的含义完全不同（"源没了" vs "要登录/被墙"），统统报
/// `network: HTTP 4xx` 会让人无从下手。
void describeHttpStatus(int status, std::string& code, std::string& message);

} // namespace yinxia::download
