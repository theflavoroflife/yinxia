// makeCurlHttpClient() 的真链路用例（design.md §16.6：vendor libcurl 之后
// "真正的 libcurl 代码路径"第一次有了自动化覆盖，按新代码对待）。
//
// download_manager 的状态机、续传、落盘那些用假 transport（fake_http.h）测过了；
// 这里测的是 CurlHttpClient 自己那一层 setopt 的组装：write 回调、header 延迟
// 交付（重定向后只交最终那份）、CURLOPT_RANGE、以及 CURLE_* 到错误码的翻译。
// 办法是测试里起一个本地 HTTP 服务器（127.0.0.1 随机端口），路由是固定的几条。
// 不走外网：外网什么都保证不了，而这层的全部价值就在于"行为可断言"。
//
// YINXIA_NO_CURL 构建里这个文件只剩一个确认 nullptr 工厂的用例——降级语义
// 在 test_download_manager.cpp 里已另行钉住。
#include <catch2/catch_test_macros.hpp>

#include <algorithm>
#include <atomic>
#include <cctype>
#include <chrono>
#include <cstdint>
#include <cstdlib>
#include <cstring>
#include <limits>
#include <mutex>
#include <string>
#include <string_view>
#include <thread>
#include <vector>

#include "download/http_client.h"

#ifndef YINXIA_NO_CURL

#if defined(__APPLE__)
#include <TargetConditionals.h>
#if TARGET_OS_IPHONE
#include "download/ca_bundle.h"
#endif
#endif
#include "util/base64.h"

// 配置期嵌进来的根证书包（所有平台都生成，所以这条包含不挑平台）。
#include "generated/download/ca_bundle_pem.h"

#ifdef _WIN32
#include <winsock2.h>
#include <ws2tcpip.h>
#else
#include <arpa/inet.h>
#include <csignal>
#include <netinet/in.h>
#include <sys/select.h>
#include <sys/socket.h>
#include <unistd.h>
#endif

namespace {

#ifdef _WIN32
using SocketHandle = SOCKET;
constexpr SocketHandle kInvalidSocket = INVALID_SOCKET;
void closeSocket(SocketHandle s) { closesocket(s); }
#else
using SocketHandle = int;
constexpr SocketHandle kInvalidSocket = -1;
void closeSocket(SocketHandle s) { ::close(s); }

// 这里的本地服务器会在客户端已经走掉之后继续写（/big 的 abort 用例）。Windows 上
// send 只是返回错误；POSIX 上却是 SIGPIPE，缺省直接结束进程——而且要看对方的
// RST 到没到才触发，iOS 模拟器里同一套用例一轮全过、一轮整个测试程序消失
// （2026-12-08 CI 第六、七轮）。App 里由 yx_init 负责忽略它（ffi_api.cpp），
// 这组用例不经过 yx_init，所以在这里自己忽略。
struct IgnoreSigpipe {
  IgnoreSigpipe() { std::signal(SIGPIPE, SIG_IGN); }
};
const IgnoreSigpipe kIgnoreSigpipe;
#endif

/// 收 n 字节 / 发一整块，各自返回 false = 连接出问题（对方 abort、掉线）。
/// 服务器对传输错误一概"关掉这条连接换下一条"，不重试——测试不需要。
bool sendAll(SocketHandle s, const char* data, size_t n) {
  size_t sent = 0;
  while (sent < n) {
    const int k = static_cast<int>(
        ::send(s, data + sent, static_cast<int>(n - sent), 0));
    if (k <= 0) return false;
    sent += static_cast<size_t>(k);
  }
  return true;
}

std::string toLowerAscii(std::string s) {
  for (char& c : s) c = static_cast<char>(std::tolower(static_cast<unsigned char>(c)));
  return s;
}

/// 一次响应。body 立即全量写出；/big 的分段发送由 handle() 特殊处理。
std::string buildResponse(int status, const std::string& extraHeaders,
                          const std::string& body) {
  std::string text;
  switch (status) {
    case 200: text = "OK"; break;
    case 206: text = "Partial Content"; break;
    case 302: text = "Found"; break;
    case 404: text = "Not Found"; break;
    default:  text = "Whatever"; break;
  }
  std::string head = "HTTP/1.1 " + std::to_string(status) + " " + text + "\r\n" +
                     extraHeaders +
                     "Content-Length: " + std::to_string(body.size()) + "\r\n" +
                     "Connection: close\r\n\r\n";
  return head + body;
}

class LocalHttpServer {
 public:
  LocalHttpServer() {
#ifdef _WIN32
    static std::once_flag wsaInit;
    std::call_once(wsaInit, [] {
      WSADATA data;
      WSAStartup(MAKEWORD(2, 2), &data);
      // 不做 WSACleanup：进程退出时系统收，测试二进制可能多线程并发用网络。
    });
#endif

    listen_ = ::socket(AF_INET, SOCK_STREAM, 0);
    REQUIRE(listen_ != kInvalidSocket);
    sockaddr_in addr{};
    addr.sin_family = AF_INET;
    addr.sin_addr.s_addr = htonl(0x7F000001); // 127.0.0.1
    addr.sin_port = 0;                        // 随机端口，测试之间不打架
    REQUIRE(::bind(listen_, reinterpret_cast<sockaddr*>(&addr), sizeof(addr)) == 0);
    REQUIRE(::listen(listen_, 8) == 0);

    sockaddr_in bound{};
    socklen_t len = sizeof(bound);
    REQUIRE(::getsockname(listen_, reinterpret_cast<sockaddr*>(&bound), &len) == 0);
    port_ = ntohs(bound.sin_port);

    thread_ = std::thread([this] { serve(); });
  }

  ~LocalHttpServer() {
    running_ = false;
    // accept 循环用 select 等待，所以这里不需要"关 socket 解锁"那种技巧：
    // 最多 100ms 后它自己看到 running_ == false 退出。
    closeSocket(listen_);
    thread_.join();
  }

  std::string url(const std::string& path) const {
    return "http://127.0.0.1:" + std::to_string(port_) + path;
  }

 private:
  void serve() {
    while (running_) {
      // select 而不是阻塞 accept：停机时不用想办法把阻塞中的 accept 叫醒。
      fd_set set;
      FD_ZERO(&set);
      FD_SET(listen_, &set);
      timeval tv{};
      tv.tv_sec = 0;
      tv.tv_usec = 100 * 1000;
      if (::select(static_cast<int>(listen_) + 1, &set, nullptr, nullptr, &tv) <= 0) {
        continue;
      }
      const SocketHandle conn = ::accept(listen_, nullptr, nullptr);
      if (conn == kInvalidSocket) continue;
      handle(conn);
      closeSocket(conn);
    }
  }

  void handle(SocketHandle conn) {
    // 3 秒收不完一个请求头就放弃：谁也不会发慢请求，只防半开连接挂死整个套件。
#ifdef _WIN32
    const DWORD ms = 3000;
    ::setsockopt(conn, SOL_SOCKET, SO_RCVTIMEO, reinterpret_cast<const char*>(&ms),
                 sizeof(ms));
#else
    timeval tv{};
    tv.tv_sec = 3;
    ::setsockopt(conn, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));
#endif

    std::string request;
    char buf[2048];
    while (request.find("\r\n\r\n") == std::string::npos && request.size() < 8192) {
      const int k = static_cast<int>(::recv(conn, buf, sizeof(buf), 0));
      if (k <= 0) return;
      request.append(buf, static_cast<size_t>(k));
    }

    // 首行 "GET /path HTTP/1.1"。
    const size_t firstSpace = request.find(' ');
    const size_t secondSpace = request.find(' ', firstSpace + 1);
    if (firstSpace == std::string::npos || secondSpace == std::string::npos) return;
    const std::string path = request.substr(firstSpace + 1, secondSpace - firstSpace - 1);

    const std::string lower = toLowerAscii(request);
    const size_t rangeAt = lower.find("range: bytes=");
    int64_t rangeFrom = -1;
    if (rangeAt != std::string::npos) {
      rangeFrom = std::atoll(lower.c_str() + rangeAt + 13);
    }

    if (path == "/ok") {
      const auto r = buildResponse(200, "", "hello world");
      sendAll(conn, r.c_str(), r.size());
    } else if (path == "/notfound") {
      const auto r = buildResponse(404, "", "nope");
      sendAll(conn, r.c_str(), r.size());
    } else if (path == "/moved") {
      const auto r = buildResponse(302, "Location: /ok\r\n", "");
      sendAll(conn, r.c_str(), r.size());
    } else if (path == "/range") {
      // 1000 字节，body[i] = '0' + i % 10，断言可以直接对出来。
      std::string body(1000, '\0');
      for (int i = 0; i < 1000; ++i) body[static_cast<size_t>(i)] =
          static_cast<char>('0' + i % 10);
      if (rangeFrom >= 0 && rangeFrom < 1000) {
        const auto tail = body.substr(static_cast<size_t>(rangeFrom));
        const auto r = buildResponse(
            206, "Content-Range: bytes " + std::to_string(rangeFrom) + "-999/1000\r\n",
            tail);
        sendAll(conn, r.c_str(), r.size());
      } else {
        const auto r = buildResponse(200, "", body);
        sendAll(conn, r.c_str(), r.size());
      }
    } else if (path == "/big") {
      // 200000 字节全 'B'，4KB 一段地写：客户端中途 abort 时本端只是 send
      // 报错、关连接，正好模拟"服务端还在推、客户端已经走了"。
      const std::string head = "HTTP/1.1 200 OK\r\nContent-Length: 200000\r\n"
                               "Connection: close\r\n\r\n";
      if (!sendAll(conn, head.c_str(), head.size())) return;
      char chunk[4096];
      std::memset(chunk, 'B', sizeof(chunk));
      int remaining = 200000;
      while (remaining > 0) {
        const int n = remaining < 4096 ? remaining : 4096;
        if (!sendAll(conn, chunk, static_cast<size_t>(n))) return;
        remaining -= n;
      }
    } else if (path == "/tofile") {
      const auto r = buildResponse(302, "Location: file:///etc/hosts\r\n", "");
      sendAll(conn, r.c_str(), r.size());
    } else if (path == "/stall") {
      // 头和几个字节之后就不动了，连接也不关：卡住的上游。最多挂 10 秒，
      // 服务器析构时提前收摊。
      const std::string head = "HTTP/1.1 200 OK\r\nContent-Length: 1000\r\n"
                               "Connection: close\r\n\r\n0123456789";
      if (!sendAll(conn, head.c_str(), head.size())) return;
      for (int i = 0; i < 1000 && running_; ++i) {
        std::this_thread::sleep_for(std::chrono::milliseconds(10));
      }
    } else {
      const auto r = buildResponse(404, "", "");
      sendAll(conn, r.c_str(), r.size());
    }
  }

  SocketHandle listen_ = kInvalidSocket;
  int port_ = 0;
  std::atomic<bool> running_{true};
  std::thread thread_;
};

/// 收集整个响应体的 sink。onData 返回值的开关在构造时给定（abort 用例用）。
struct MemorySink {
  yinxia::download::HttpSink asSink() {
    yinxia::download::HttpSink sink;
    sink.onHeaders = [this](const yinxia::download::HttpHeaders& h) {
      headers.push_back(h);
      return acceptHeaders;
    };
    sink.onData = [this](const char* data, size_t n) {
      body.append(data, n);
      ++chunks;
      return chunks < maxChunks; // maxChunks = 0/负数 = 永远 false（第一个块就中止）
    };
    return sink;
  }

  std::vector<yinxia::download::HttpHeaders> headers;
  std::string body;
  int chunks = 0;
  long maxChunks = std::numeric_limits<long>::max();
  bool acceptHeaders = true;
};

} // namespace

TEST_CASE("the real libcurl client serves a plain GET end to end", "[download][http]") {
  LocalHttpServer server;
  auto client = yinxia::download::makeCurlHttpClient();
  REQUIRE(client != nullptr);

  MemorySink sink;
  yinxia::download::HttpRequest request;
  request.url = server.url("/ok");
  const auto result = client->fetch(request, sink.asSink());

  CHECK(result.ok());
  CHECK(result.errorCode.empty());
  CHECK(result.headers.status == 200);
  CHECK(result.headers.contentLength == 11);
  CHECK(result.headers.resumed == false);
  CHECK(result.bytesReceived == 11);
  CHECK(sink.body == "hello world");
  CHECK(sink.headers.size() == 1); // 头只交付一次，哪怕传输分了好几块
}

TEST_CASE("an HTTP 404 is a successful response, not a fetch error", "[download][http]") {
  LocalHttpServer server;
  auto client = yinxia::download::makeCurlHttpClient();

  MemorySink sink;
  yinxia::download::HttpRequest request;
  request.url = server.url("/notfound");
  const auto result = client->fetch(request, sink.asSink());

  // §6.5 的立场：4xx/5xx 是一次成功请求得到的响应，交给上层看 status。
  CHECK(result.ok());
  CHECK(result.errorCode.empty());
  CHECK(result.headers.status == 404);
  CHECK(sink.body == "nope");
}

TEST_CASE("redirects are followed and only the final headers are delivered",
          "[download][http]") {
  LocalHttpServer server;
  auto client = yinxia::download::makeCurlHttpClient();

  MemorySink sink;
  yinxia::download::HttpRequest request;
  request.url = server.url("/moved"); // 302 → /ok
  const auto result = client->fetch(request, sink.asSink());

  CHECK(result.ok());
  // 头延迟到第一块响应体才交付（见 http_client.cpp 的 Transfer::deliverHeaders），
  // 重定向的每一跳都会来一份头，但调用方必须只看到最后那一跳的。
  CHECK(result.headers.status == 200);
  CHECK(sink.headers.size() == 1);
  CHECK(result.headers.status == sink.headers[0].status);
  CHECK(sink.body == "hello world");
}

TEST_CASE("a 206 response reports resumed with the tail of the file",
          "[download][http]") {
  LocalHttpServer server;
  auto client = yinxia::download::makeCurlHttpClient();

  MemorySink sink;
  yinxia::download::HttpRequest request;
  request.url = server.url("/range");
  request.rangeFrom = 500;
  const auto result = client->fetch(request, sink.asSink());

  CHECK(result.ok());
  CHECK(result.headers.status == 206);
  CHECK(result.headers.resumed == true);
  CHECK(result.headers.contentLength == 500);
  CHECK(result.bytesReceived == 500);

  std::string expected(500, '\0');
  for (int i = 500; i < 1000; ++i) expected[static_cast<size_t>(i - 500)] =
      static_cast<char>('0' + i % 10);
  CHECK(sink.body == expected);
}

TEST_CASE("a server that ignores Range leaves resumed false and serves the whole file",
          "[download][http]") {
  LocalHttpServer server;
  auto client = yinxia::download::makeCurlHttpClient();

  MemorySink sink;
  yinxia::download::HttpRequest request;
  request.url = server.url("/ok"); // 不认 Range，回 200 + 完整体
  request.rangeFrom = 3;
  const auto result = client->fetch(request, sink.asSink());

  // resumed == false 是调用方"把已下的部分丢掉从头写"的信号（§6.5）。
  CHECK(result.ok());
  CHECK(result.headers.status == 200);
  CHECK(result.headers.resumed == false);
  CHECK(result.bytesReceived == 11);
  CHECK(sink.body == "hello world");
}

TEST_CASE("a sink returning false aborts the transfer as cancelled",
          "[download][http]") {
  LocalHttpServer server;
  auto client = yinxia::download::makeCurlHttpClient();

  MemorySink sink;
  sink.maxChunks = 1; // 第一块之后就喊停（暂停/取消在真实链路上就走这条路）
  yinxia::download::HttpRequest request;
  request.url = server.url("/big");
  const auto result = client->fetch(request, sink.asSink());

  // abort 是"调用方要求的"，不是网络错误——区分错了的话暂停会被当成失败。
  CHECK_FALSE(result.ok());
  CHECK(result.cancelled == true);
  CHECK(result.errorCode.empty());
  // 被 onData 拒掉的那一块不计入 bytesReceived（返回 false = "这块我没收下"，
  // http_client.cpp 的 onWrite 在计数之前就 return 了），所以这里是 0；
  // 数据确实流过则由 sink 自己的记录证明。
  CHECK(result.bytesReceived == 0);
  CHECK(sink.body.size() > 0);
  CHECK(sink.body.size() < 200000);
  CHECK(sink.chunks == 1);
}

TEST_CASE("connection refused maps to the network error code", "[download][http]") {
  auto client = yinxia::download::makeCurlHttpClient();

  MemorySink sink;
  yinxia::download::HttpRequest request;
  request.url = "http://127.0.0.1:1/"; // 1 号端口上不会有东西在听
  request.connectTimeoutMs = 3000;
  const auto result = client->fetch(request, sink.asSink());

  CHECK_FALSE(result.ok());
  CHECK(result.cancelled == false);
  CHECK(result.errorCode == "network");
  CHECK_FALSE(result.errorMessage.empty());
  CHECK(result.bytesReceived == 0);
}

TEST_CASE("only http and https are fetched, directly or through a redirect",
          "[download][http]") {
  // URL 是曲源 API 给的远端数据：file:// 会把本机文件"下载"进音乐目录。
  LocalHttpServer server;
  auto client = yinxia::download::makeCurlHttpClient();

  for (const std::string url : {std::string("file:///etc/hosts"), server.url("/tofile")}) {
    INFO(url);
    MemorySink sink;
    yinxia::download::HttpRequest request;
    request.url = url;
    const auto result = client->fetch(request, sink.asSink());
    CHECK(result.errorCode == "network");
    CHECK(sink.body.empty());
  }
}

TEST_CASE("shouldAbort stops a stalled transfer without waiting for data",
          "[download][http]") {
  // 暂停 / 关机落在卡住的连接上：没有新数据就没有 onData 可以喊停，
  // 只能靠进度回调。不然要等低速超时（默认 30 秒）。
  LocalHttpServer server;
  auto client = yinxia::download::makeCurlHttpClient();

  MemorySink sink;
  auto httpSink = sink.asSink();
  std::atomic<bool> stop{false};
  httpSink.shouldAbort = [&] { return stop.load(); };
  std::thread stopper([&] {
    std::this_thread::sleep_for(std::chrono::milliseconds(300));
    stop = true;
  });

  yinxia::download::HttpRequest request;
  request.url = server.url("/stall");
  const auto started = std::chrono::steady_clock::now();
  const auto result = client->fetch(request, httpSink);
  const auto elapsed = std::chrono::steady_clock::now() - started;
  stopper.join();

  CHECK(result.cancelled);
  CHECK(result.errorCode.empty());
  CHECK(sink.body == "0123456789");
  CHECK(elapsed < std::chrono::seconds(5));
}

TEST_CASE("the embedded Mozilla root bundle is a PEM that parses back into certificates",
          "[download][http][ca-bundle]") {
  // 根证书包是配置期从 third_party/cacert/cacert.pem 嵌进来的（core/CMakeLists.txt），
  // 运行时只有 iOS 读它（design.md §20.3）。这条在哪个平台都跑：验嵌进来的东西在
  // 形状上是对的——每一段都是完整的 PEM、base64 能解回来、解出来是 DER 证书（开头
  // 0x30）。真的拿它去握手由下面 [ios][live] 那条盖（CI 的模拟器那一档）。
  const std::string pem(kYinxiaCaBundlePem);

  constexpr std::string_view kBegin = "-----BEGIN CERTIFICATE-----\n";
  constexpr std::string_view kEnd = "-----END CERTIFICATE-----\n";
  size_t certificates = 0;
  for (size_t pos = pem.find(kBegin); pos != std::string::npos;
       pos = pem.find(kBegin, pos + kBegin.size())) {
    const size_t body = pos + kBegin.size();
    const size_t end = pem.find(kEnd, body);
    REQUIRE(end != std::string::npos);

    std::string base64;
    for (size_t i = body; i < end; ++i) {
      const char c = pem[i];
      // 先算成 bool、整体再加括号才断言：Catch2 会把「c == '\n' || x」拆成两个
      // 操作数分别记录，而它不接受这样拼出来的比较。
      const bool isBase64 = std::isalnum(static_cast<unsigned char>(c)) != 0 || c == '+' ||
                            c == '/' || c == '=';
      const bool allowed = c == '\n' || isBase64;
      REQUIRE(allowed);
      if (c != '\n') base64 += c;
    }
    const auto der = yinxia::util::base64Decode(base64);
    REQUIRE(der.has_value());
    REQUIRE(der->size() > 100);
    REQUIRE(static_cast<unsigned char>((*der)[0]) == 0x30);
    ++certificates;
  }
  // 包里有一百多张根证书；少于 50 张说明嵌入时被截断了。
  CHECK(certificates >= 50);
  size_t endMarkers = 0;
  for (size_t pos = pem.find(kEnd); pos != std::string::npos;
       pos = pem.find(kEnd, pos + kEnd.size())) {
    ++endMarkers;
  }
  CHECK(endMarkers == certificates);
}

#if defined(__APPLE__) && TARGET_OS_IPHONE
TEST_CASE("iOS: a real HTTPS request verifies against the embedded root bundle",
          "[download][http][ios][live]") {
  // 真握手：嵌入的根证书 + Mbed TLS 后端能不能过一张公网证书。要外网，所以缺省
  // 跳过，只有 CI 的模拟器那一档设了 YINXIA_LIVE_HTTPS=1 才跑（design.md §20.3）。
  if (std::getenv("YINXIA_LIVE_HTTPS") == nullptr) {
    SKIP("set YINXIA_LIVE_HTTPS=1 to run (needs network)");
  }
  auto client = yinxia::download::makeCurlHttpClient();
  MemorySink sink;
  auto httpSink = sink.asSink();
  yinxia::download::HttpRequest request;
  request.url = "https://www.gstatic.com/generate_204";
  const auto result = client->fetch(request, httpSink);
  INFO("error: " << result.errorCode << " " << result.errorMessage);
  CHECK(result.errorCode.empty());
  CHECK(result.headers.status == 204);
}

#endif // iOS

#else // YINXIA_NO_CURL

TEST_CASE("makeCurlHttpClient is nullptr in a build without libcurl",
          "[download][http]") {
  CHECK(yinxia::download::makeCurlHttpClient() == nullptr);
  CHECK(yinxia::download::hasHttpSupport() == false);
}

#endif // YINXIA_NO_CURL
