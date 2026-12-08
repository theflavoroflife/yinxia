// http_client.h 的 libcurl 实现。整个文件在 YINXIA_NO_CURL 下退化成一个
// 返回 nullptr 的工厂（design.md §16.6 的降级构建）。
#include "download/http_client.h"

#include <string>

#ifndef YINXIA_NO_CURL
#include <curl/curl.h>

#include <mutex>

#ifdef __ANDROID__
#include <filesystem>
#include <system_error>
#endif

#include "download/ca_bundle.h"
#endif

namespace yinxia::download {

#ifndef YINXIA_NO_CURL

namespace {

// curl_global_init 不是线程安全的，而且整个进程只该调一次。放在这里而不是
// yx_init 里，是因为核心的其它部分完全不该知道 libcurl 的存在。
void ensureGlobalInit() {
  static std::once_flag once;
  std::call_once(once, [] { curl_global_init(CURL_GLOBAL_DEFAULT); });
}

#ifdef __ANDROID__
// Android 没有 CA bundle 文件，系统信任的根证书是一个目录、一证一文件
// （OpenSSL 的 <hash>.0 命名，Mbed TLS 的 parse_path 照样认）。14 起可随
// Conscrypt 模块更新的那份在 /apex 下，旧系统只有 /system 那份（design.md
// §18.9）。用户自己装的证书不认——和大多数 App 的默认行为一致。
const char* androidCaPath() {
  static const std::string path = [] {
    for (const char* dir : {"/apex/com.android.conscrypt/cacerts",
                            "/system/etc/security/cacerts"}) {
      std::error_code ec;
      if (std::filesystem::is_directory(dir, ec)) return std::string(dir);
    }
    return std::string();
  }();
  return path.empty() ? nullptr : path.c_str();
}
#endif

#if defined(__APPLE__) && TARGET_OS_IPHONE
// iOS 的根证书见 ca_bundle.h。curl 在 setopt 时把 blob 拷一份（CURL_BLOB_COPY），
// 所以这里的内存活多久都无所谓；导不出证书就返回 nullptr，请求照发、只是会以
// 证书校验失败收场，错误信息和别的证书问题一样。
const curl_blob* iosCaBlob() {
  const std::string& pem = yinxia::download::systemCaBundlePem();
  if (pem.empty()) return nullptr;
  static const curl_blob blob = {const_cast<char*>(pem.data()), pem.size(), CURL_BLOB_COPY};
  return &blob;
}
#endif

// 一次 fetch 的可变状态，挂在 write 回调的 userdata 上。
struct Transfer {
  const HttpSink* sink = nullptr;
  HttpResult* result = nullptr;
  CURL* curl = nullptr;
  bool headersDelivered = false;
  bool abortedBySink = false;

  // 响应头**不在 header 回调里交付**，而是拖到第一块响应体（或者整个请求结束）
  // 才交付。理由是跟随重定向时每一跳都会来一份 header 块，在那里面分辨
  // "哪一份才是最终响应"要自己数 3xx；而 curl_easy_getinfo 拿到的始终是最后
  // 一跳的结果，等到有 body 的时候问它，答案天然就是对的。
  bool deliverHeaders() {
    if (headersDelivered) return true;
    headersDelivered = true;

    long status = 0;
    curl_easy_getinfo(curl, CURLINFO_RESPONSE_CODE, &status);
    curl_off_t length = -1;
    curl_easy_getinfo(curl, CURLINFO_CONTENT_LENGTH_DOWNLOAD_T, &length);

    result->headers.status = static_cast<int>(status);
    result->headers.contentLength = length < 0 ? -1 : static_cast<int64_t>(length);
    // 只认 206。有些服务端对 Range 请求回 200 + 完整文件，那不是续传，
    // 调用方必须从头写（§6.5 "服务端不支持 206 时从头下并提示"）。
    result->headers.resumed = status == 206;

    return !sink->onHeaders || sink->onHeaders(result->headers);
  }
};

size_t onWrite(char* ptr, size_t size, size_t nmemb, void* userdata) {
  auto* t = static_cast<Transfer*>(userdata);
  const size_t n = size * nmemb;
  if (!t->deliverHeaders()) {
    t->abortedBySink = true;
    return 0; // != n 会让 curl 以 CURLE_WRITE_ERROR 收尾
  }
  if (t->sink->onData && !t->sink->onData(ptr, n)) {
    t->abortedBySink = true;
    return 0;
  }
  t->result->bytesReceived += static_cast<int64_t>(n);
  return n;
}

// 连接卡住、一块数据都不来的时候 onWrite 不会被调到，暂停/取消只能从这里
// 插进去。返回非 0 让 curl 以 CURLE_ABORTED_BY_CALLBACK 收尾。
int onXferInfo(void* userdata, curl_off_t, curl_off_t, curl_off_t, curl_off_t) {
  auto* t = static_cast<Transfer*>(userdata);
  if (t->sink->shouldAbort && t->sink->shouldAbort()) {
    t->abortedBySink = true;
    return 1;
  }
  return 0;
}

class CurlHttpClient final : public HttpClient {
 public:
  CurlHttpClient() { ensureGlobalInit(); }

  HttpResult fetch(const HttpRequest& request, const HttpSink& sink) override {
    HttpResult result;
    CURL* curl = curl_easy_init();
    if (curl == nullptr) {
      result.errorCode = "internal";
      result.errorMessage = "curl_easy_init 失败";
      return result;
    }

    Transfer transfer;
    transfer.sink = &sink;
    transfer.result = &result;
    transfer.curl = curl;

    char errbuf[CURL_ERROR_SIZE] = {0};
    const std::string range = std::to_string(request.rangeFrom) + "-";

    curl_easy_setopt(curl, CURLOPT_URL, request.url.c_str());
    curl_easy_setopt(curl, CURLOPT_ERRORBUFFER, errbuf);
    curl_easy_setopt(curl, CURLOPT_WRITEFUNCTION, onWrite);
    curl_easy_setopt(curl, CURLOPT_WRITEDATA, &transfer);
    curl_easy_setopt(curl, CURLOPT_XFERINFOFUNCTION, onXferInfo);
    curl_easy_setopt(curl, CURLOPT_XFERINFODATA, &transfer);
    curl_easy_setopt(curl, CURLOPT_NOPROGRESS, 0L);
    // URL 来自曲源 API（远端数据）。只放 http/https：不收这一道，`file://`
    // 会把本机任意文件"下载"进音乐目录，一跳 302 到 file:// 也一样。
    curl_easy_setopt(curl, CURLOPT_PROTOCOLS_STR, "http,https");
    curl_easy_setopt(curl, CURLOPT_REDIR_PROTOCOLS_STR, "http,https");
    curl_easy_setopt(curl, CURLOPT_FOLLOWLOCATION, 1L);
    curl_easy_setopt(curl, CURLOPT_MAXREDIRS, 5L);
    // 多线程里必须关信号：curl 默认用 SIGALRM 做 DNS 超时，在工作线程上触发
    // 会把信号送到任意线程，表现是进程莫名其妙地挂掉。
    curl_easy_setopt(curl, CURLOPT_NOSIGNAL, 1L);
#ifdef __ANDROID__
    if (const char* ca = androidCaPath()) curl_easy_setopt(curl, CURLOPT_CAPATH, ca);
#elif defined(__APPLE__) && TARGET_OS_IPHONE
    if (const curl_blob* ca = iosCaBlob()) curl_easy_setopt(curl, CURLOPT_CAINFO_BLOB, ca);
#endif
    curl_easy_setopt(curl, CURLOPT_CONNECTTIMEOUT_MS,
                     static_cast<long>(request.connectTimeoutMs));
    curl_easy_setopt(curl, CURLOPT_LOW_SPEED_LIMIT,
                     static_cast<long>(request.lowSpeedLimit));
    curl_easy_setopt(curl, CURLOPT_LOW_SPEED_TIME,
                     static_cast<long>(request.lowSpeedTimeMs / 1000));
    // 刻意**不开** CURLOPT_ACCEPT_ENCODING：开了之后 Content-Length 说的是压缩
    // 后的长度，而落盘的是解压后的字节，续传的 Range 偏移和大小校验会全错。
    // 音频文件本来也压不动。
    if (request.rangeFrom > 0) {
      curl_easy_setopt(curl, CURLOPT_RANGE, range.c_str());
    }
    if (request.maxBytesPerSecond > 0) {
      curl_easy_setopt(curl, CURLOPT_MAX_RECV_SPEED_LARGE,
                       static_cast<curl_off_t>(request.maxBytesPerSecond));
    }
    if (!request.userAgent.empty()) {
      curl_easy_setopt(curl, CURLOPT_USERAGENT, request.userAgent.c_str());
    }
    // 额外的头（L2 的 Authorization）。curl_slist 拷贝了字符串，但列表本身要活到
    // curl_easy_perform 之后才能释放。
    curl_slist* headerList = nullptr;
    for (const auto& [name, value] : request.extraHeaders) {
      headerList = curl_slist_append(headerList, (name + ": " + value).c_str());
    }
    if (headerList) curl_easy_setopt(curl, CURLOPT_HTTPHEADER, headerList);

    const CURLcode code = curl_easy_perform(curl);
    if (headerList) curl_slist_free_all(headerList);

    // 没有响应体的响应（416、304、HEAD 式的空 200）走不到 write 回调，
    // 但调用方同样需要知道状态码。
    if (code == CURLE_OK && !transfer.headersDelivered) {
      transfer.deliverHeaders();
    }

    if (transfer.abortedBySink) {
      result.cancelled = true;
    } else if (code != CURLE_OK) {
      // 4xx/5xx 不在这里——没开 FAILONERROR，它们是正常返回的响应。
      result.errorCode = "network";
      result.errorMessage = errbuf[0] != '\0' ? errbuf : curl_easy_strerror(code);
    }

    curl_easy_cleanup(curl);
    return result;
  }
};

} // namespace

std::unique_ptr<HttpClient> makeCurlHttpClient() {
  return std::make_unique<CurlHttpClient>();
}

bool hasHttpSupport() { return true; }

#else // YINXIA_NO_CURL

std::unique_ptr<HttpClient> makeCurlHttpClient() { return nullptr; }

bool hasHttpSupport() { return false; }

#endif

} // namespace yinxia::download
