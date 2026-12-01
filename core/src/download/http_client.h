// 下载器唯一需要的外部能力：把一个 URL 的字节流式地交出来（design.md §6.5）。
//
// 为什么是一个抽象接口，而不是直接写 libcurl 调用：
//   - libcurl 是**可选依赖**（core/CMakeLists.txt 里 find_package(CURL QUIET)，
//     找不到就定义 YINXIA_NO_CURL）。队列状态机、续传、原子改名、入库这些逻辑
//     和 HTTP 实现无关，不该因为这台机器没装 curl 就整块编不出来；
//   - 下载的难点全在**边界情况**上：服务端不认 Range、中途断流、Content-Length
//     撒谎、暂停正好发生在写盘途中。拿真网络测这些要么不可能、要么不稳定。
//     换成假 transport 之后每一条都是确定性的用例（见 core/tests/fake_http.h）。
// 这和 transcode/ 用假 ffmpeg 测 runner 是同一招（§14.7）。
#pragma once

#include <cstddef>
#include <cstdint>
#include <functional>
#include <memory>
#include <string>
#include <utility>
#include <vector>

namespace yinxia::download {

/// 一次请求。
struct HttpRequest {
  std::string url;

  /// >0 表示带 `Range: bytes=<rangeFrom>-` 续传。服务端可以不理它，
  /// 那时 [HttpResult::resumed] 是 false，调用方必须把已下的部分丢掉重来。
  int64_t rangeFrom = 0;

  /// 限速，字节/秒。0 = 不限。
  int64_t maxBytesPerSecond = 0;

  /// 空 = 用实现的默认值。在线曲源有的会按 UA 拒绝请求（§6.4）。
  std::string userAgent;

  /// 随请求额外带的头（L2 从 yinxiad 拉文件要 `Authorization: Bearer …`，§6.7）。
  std::vector<std::pair<std::string, std::string>> extraHeaders;

  /// 连接超时（毫秒）。注意**没有总超时**：一首 50MB 的无损在慢网上跑十分钟
  /// 是正常的，按总时长掐掉只会让大文件永远下不完。传输过程中的卡死由
  /// [lowSpeedLimit] / [lowSpeedTimeMs] 兜底。
  int connectTimeoutMs = 15000;

  /// 连续 [lowSpeedTimeMs] 毫秒速度低于 [lowSpeedLimit] 字节/秒就判定断流。
  int64_t lowSpeedLimit = 1;
  int lowSpeedTimeMs = 30000;
};

/// 响应头到手时的回调参数。独立成结构体是为了以后加字段（ETag、
/// Content-Type）不用改每一处回调签名。
struct HttpHeaders {
  int status = 0;

  /// **这次响应体**的长度，不是文件总长：206 时它等于剩余字节数。
  /// -1 = 服务端没给（chunked 传输）。
  int64_t contentLength = -1;

  /// 服务端确实返回了 206 Partial Content。请求里 rangeFrom==0 时恒为 false。
  bool resumed = false;
};

/// 流式回调。两个都在 [HttpClient::fetch] 的调用线程上跑，**不要**在里面做
/// 长时间阻塞的事——那会直接拖慢这条连接的吞吐。
struct HttpSink {
  /// 响应头到手。返回 false 表示"不要这个响应"（比如状态码不对），
  /// fetch 会以 cancelled 收尾。
  std::function<bool(const HttpHeaders&)> onHeaders;

  /// 一块响应体。返回 false 中止传输——暂停和取消都走这条路。
  std::function<bool(const char* data, size_t n)> onData;

  /// 传输过程中被定期轮询（libcurl 的进度回调：连接空闲时也大约每秒一次）。
  /// 返回 true 中止传输，结局同 onData 返回 false（cancelled）。只靠 onData
  /// 的话，暂停/关机要等下一块数据到达才生效——卡住的连接上那就是低速超时
  /// 的 30 秒，yx_shutdown 会跟着挂这么久。可以不给。
  std::function<bool()> shouldAbort;
};

/// 一次 fetch 的结局。
struct HttpResult {
  HttpHeaders headers;

  /// 实际交给 [HttpSink::onData] 的字节数。校验 Content-Length 用它，
  /// 而不是用文件大小——文件里还有上次续传留下的部分。
  int64_t bytesReceived = 0;

  /// 是回调返回 false 中止的（暂停/取消），不是出错。
  bool cancelled = false;

  /// 空 = 成功。非空时取 §4.4 的码：`network`（连不上、断流、DNS）、
  /// `io_error`（写盘失败由调用方的 onData 决定，这里只在实现自身出错时用）、
  /// `unsupported`（没有可用的 HTTP 实现）。HTTP 层面的 4xx/5xx **不算错误**，
  /// 它是一次成功的请求得到的一个响应，由调用方看 status 决定怎么办。
  std::string errorCode;
  std::string errorMessage;

  bool ok() const { return errorCode.empty() && !cancelled; }
};

class HttpClient {
 public:
  virtual ~HttpClient() = default;

  /// 同步执行一次请求。线程安全要求：**同一个 HttpClient 可以被多个线程同时
  /// 调用**（§4.5 的 download ×3 共用一个实例）。
  virtual HttpResult fetch(const HttpRequest& request, const HttpSink& sink) = 0;
};

/// 基于 libcurl 的实现。编译时没有 libcurl（YINXIA_NO_CURL）就返回 nullptr——
/// 不是抛异常：调用方（DownloadManager）要能在没有网络能力的构建里正常构造，
/// 只是一入队就把任务标成 failed/`unsupported`。
std::unique_ptr<HttpClient> makeCurlHttpClient();

/// 这个构建里到底有没有真的 HTTP 能力。FFI 的 `app.info` 会回显它，
/// 免得用户对着一个永远失败的下载队列猜原因。
bool hasHttpSupport();

} // namespace yinxia::download
