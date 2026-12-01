// 可编程的假 HttpClient。下载器的用例全都用它，一次真实的网络请求都不发。
//
// 为什么不起一个本地 HTTP 服务：要测的恰恰是**不听话的服务端**——不认 Range
// 的、Content-Length 撒谎的、传到一半断掉的、回 416 的。真服务端要么不会这么
// 干，要么要为每种行为写一段服务端代码，而那段代码本身又没人测。
#pragma once

#include <algorithm>
#include <cstring>
#include <functional>
#include <map>
#include <mutex>
#include <string>
#include <utility>
#include <vector>

#include "download/http_client.h"

namespace yxtest {

class FakeHttp final : public yinxia::download::HttpClient {
 public:
  struct Route {
    /// 完整文件内容。续传时由这里切片。
    std::string body;

    /// 覆盖响应状态。200 以外的值会原样返回，body 当成错误页。
    int status = 200;

    /// false = 无视 Range，永远回 200 + 整个文件（§6.5 要处理的那种服务端）。
    bool supportsRange = true;

    /// -2 = 据实上报；其它值原样当成 Content-Length 发出去（用来伪造
    /// "服务端撒谎"和 chunked 的 -1）。
    int64_t contentLength = -2;

    /// 每次 onData 交付多少字节。调小可以让"下到一半暂停"稳定复现。
    size_t chunkSize = 4096;

    /// >=0 表示发够这么多字节就断流（返回 network 错误）。
    int64_t failAfterBytes = -1;

    /// 每块数据交付后调一次，可以在里面改路由表模拟"重试时源变了"。
    std::function<void()> afterChunk;
  };

  void addRoute(const std::string& url, Route route) {
    std::lock_guard<std::mutex> lock(mutex_);
    routes_[url] = std::move(route);
  }

  /// 一个最常用的路由：给定内容、规规矩矩支持续传。
  void addFile(const std::string& url, std::string body, size_t chunkSize = 4096) {
    Route r;
    r.body = std::move(body);
    r.chunkSize = chunkSize;
    addRoute(url, std::move(r));
  }

  /// 每次 fetch 进出各调一次。用来观察"同时有几个请求在飞"——这是并发闸门
  /// 唯一能被外部看见的证据，Route 上的 afterChunk 只看得到单个传输的内部。
  /// 赋值要在任何 fetch 开始之前完成（它们不受 mutex_ 保护）。
  std::function<void()> onFetchEnter;
  std::function<void()> onFetchExit;

  yinxia::download::HttpResult fetch(const yinxia::download::HttpRequest& request,
                                     const yinxia::download::HttpSink& sink) override {
    if (onFetchEnter) onFetchEnter();
    struct ExitGuard {
      const std::function<void()>* fn;
      ~ExitGuard() {
        if (*fn) (*fn)();
      }
    } guard{&onFetchExit};

    using namespace yinxia::download;
    Route route;
    {
      std::lock_guard<std::mutex> lock(mutex_);
      ++requests_;
      rangeStarts_.push_back(request.rangeFrom);
      urls_.push_back(request.url);
      lastHeaders_ = request.extraHeaders;
      auto it = routes_.find(request.url);
      if (it == routes_.end()) {
        route.status = 404;
        route.body = "not found";
      } else {
        route = it->second;
      }
    }

    HttpResult result;
    HttpHeaders headers;
    headers.status = route.status;

    int64_t offset = 0;
    if (route.status == 200 && request.rangeFrom > 0) {
      if (!route.supportsRange) {
        // 无视 Range：回 200 + 整个文件。
        headers.status = 200;
      } else if (request.rangeFrom > static_cast<int64_t>(route.body.size())) {
        headers.status = 416;
        route.body.clear();
      } else {
        headers.status = 206;
        headers.resumed = true;
        offset = request.rangeFrom;
      }
    }

    const int64_t remaining = static_cast<int64_t>(route.body.size()) - offset;
    headers.contentLength = route.contentLength == -2 ? remaining : route.contentLength;

    if (sink.onHeaders && !sink.onHeaders(headers)) {
      result.headers = headers;
      result.cancelled = true;
      return result;
    }
    result.headers = headers;

    const char* data = route.body.data() + offset;
    int64_t sent = 0;
    while (sent < remaining) {
      if (route.failAfterBytes >= 0 && sent >= route.failAfterBytes) {
        result.bytesReceived = sent;
        result.errorCode = "network";
        result.errorMessage = "连接被对端重置（假的）";
        return result;
      }
      int64_t n = std::min<int64_t>(static_cast<int64_t>(route.chunkSize), remaining - sent);
      if (route.failAfterBytes >= 0) n = std::min(n, route.failAfterBytes - sent);
      if (n <= 0) n = 1;
      if (sink.onData && !sink.onData(data + sent, static_cast<size_t>(n))) {
        result.bytesReceived = sent;
        result.cancelled = true;
        return result;
      }
      sent += n;
      if (route.afterChunk) route.afterChunk();
    }
    result.bytesReceived = sent;
    return result;
  }

  int requests() const {
    std::lock_guard<std::mutex> lock(mutex_);
    return requests_;
  }

  std::vector<int64_t> rangeStarts() const {
    std::lock_guard<std::mutex> lock(mutex_);
    return rangeStarts_;
  }

  std::vector<std::string> urls() const {
    std::lock_guard<std::mutex> lock(mutex_);
    return urls_;
  }

  /// 最近一次请求带的额外头（L2 的 Authorization，HttpRequest::extraHeaders）。
  std::vector<std::pair<std::string, std::string>> lastHeaders() const {
    std::lock_guard<std::mutex> lock(mutex_);
    return lastHeaders_;
  }

 private:
  mutable std::mutex mutex_;
  std::map<std::string, Route> routes_;
  int requests_ = 0;
  std::vector<int64_t> rangeStarts_;
  std::vector<std::string> urls_;
  std::vector<std::pair<std::string, std::string>> lastHeaders_;
};

} // namespace yxtest
