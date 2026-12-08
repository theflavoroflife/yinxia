// design.md §14.1：实现 yx/ffi.h 的四个导出符号 + yx_abi_version。
// 这是核心对外的唯一 C ABI 边界，新增能力一律通过 yx_call 的 method 扩展，
// 不要在这里新增导出符号。
#include "yx/ffi.h"

#include <csignal>
#include <cstdlib>
#include <cstring>
#include <filesystem>
#include <memory>
#include <stdexcept>
#include <string>
#include <unordered_set>

#include "dispatch.h"
#include "c_string.h"
#include "crash_record.h"
#include "yx/context.h"
#include "util/json.h"
#include "util/log.h"

using yinxia::Json;
using yinxia::core::CoreContext;
using yinxia::core::ffi::dupCString;

namespace {

// dispatch.cpp 抛出的 runtime_error 用 "code: message" 的约定拼接；
// 这里拆出前缀当 error.code。
//
// 前缀必须命中 §4.4 的错误码表才算数——db/ 层抛的异常（"repo_playlists: ..."）
// 和标准库异常（"basic_string: ..."）同样是 "前缀: 正文" 的形状，不白名单过滤
// 的话会把实现细节当成错误码漏给前端，Dart 侧的 CoreException 映射也就失效了。
// 认不出来的一律归为 internal，message 原样保留以便排查。
std::string extractErrorCode(const std::string& what) {
  static const std::unordered_set<std::string> kKnownCodes = {
      "invalid_arg", "not_found", "io_error",  "db_error",    "busy",
      "cancelled",   "unsupported", "network", "no_space",    "internal",
      "method_not_found",
      // §19.10.6：投递箱文件解不开（密钥不对 / 字节被改过 / 作者或文件名对不上）。
      // 和 internal 分开，Dart 侧要据此「跳过且不推进游标」而不是当故障报警。
      "tampered",
  };
  auto pos = what.find(':');
  if (pos == std::string::npos) return "internal";
  auto code = what.substr(0, pos);
  return kKnownCodes.count(code) ? code : "internal";
}

} // namespace

// yx_ctx 对外是 opaque 指针，这里给出真正的定义：
// 持有 CoreContext（§14.1 的核心状态）+ 事件回调。
struct yx_ctx {
  CoreContext core;
  yx_event_fn onEvent = nullptr;
  void* userData = nullptr;
  /// 这个 ctx 有没有装过日志（§8.1）。装过才在 yx_shutdown 里卸一层——
  /// initLogging/shutdownLogging 是按调用次数配对的。
  bool ownsLogging = false;
};

extern "C" int32_t yx_abi_version(void) { return YX_ABI_VERSION; }

extern "C" yx_ctx* yx_init(const char* paths_json, yx_event_fn on_event, void* user_data, char** err) {
#ifndef _WIN32
  // POSIX 上往对方已经关掉的连接里写会触发 SIGPIPE，缺省处置是直接结束进程
  // （Windows 上只是 send 返回一个错误）。核心的网络 I/O 走 libcurl + Mbed TLS，
  // Mbed TLS 发送用的是 write()，带不了 MSG_NOSIGNAL：服务器先断开、客户端恰好
  // 在这一瞬间写入，整个 App 就会消失。所以进核心之前先把它改成「只返回错误」。
  // 这是进程级的设置，只会被改一次；2026-12-08 在 iOS 模拟器里跑单测时撞上的。
  std::signal(SIGPIPE, SIG_IGN);
#endif
  // 放在 try 外面：openDatabase 抛出来时 ctx 已经随栈展开析构了，catch 里
  // 还得知道要不要把刚装上的那层日志卸掉，否则引用计数漏一层、日志文件一直开着。
  bool installedLogging = false;
  try {
    if (paths_json == nullptr) throw std::runtime_error("invalid_arg: paths_json is null");
    auto parsed = Json::parse(paths_json);
    auto ctx = std::make_unique<yx_ctx>();
    ctx->core.paths.dataDir = parsed.value("dataDir", std::string());
    // dbPath 是显式覆盖（测试可以传 ":memory:"）；没给就落在 dataDir 下。
    ctx->core.paths.dbPath = parsed.value("dbPath", std::string());
    if (ctx->core.paths.dbPath.empty()) {
      if (ctx->core.paths.dataDir.empty()) {
        throw std::runtime_error("invalid_arg: dataDir is required");
      }
      ctx->core.paths.dbPath =
          (std::filesystem::path(ctx->core.paths.dataDir) / "yinxia.db").string();
    }
    ctx->onEvent = on_event;
    ctx->userData = user_data;
    ctx->core.setEventCallback(on_event, user_data);

    // 日志是**按需装**的（§14.8 的第 2 条）：paths_json 给了非空的 logDir 才
    // 往磁盘上写，不给就整个关掉。App 按 §8.1 传 `<dataDir>/logs`。
    //
    // 为什么不默认按 dataDir 推出来：`ctest` 的几百个用例都带着一个临时目录当
    // dataDir，默认开着就会在每个临时目录里留下打开的文件句柄，Windows 上那些
    // 目录随后删不掉。让调用方显式要，核心保持"不被要求就不写盘"。
    {
      yinxia::util::LogConfig logConfig;
      if (parsed.contains("logDir")) {
        logConfig.dir = parsed.value("logDir", std::string());
      }
      logConfig.level = yinxia::util::parseLogLevel(parsed.value("logLevel", std::string("info")));
      if (!logConfig.dir.empty()) {
        ctx->ownsLogging = yinxia::util::initLogging(logConfig);
        installedLogging = ctx->ownsLogging;
      }
    }

    // 建目录 + 打开连接 + 跑 migration。失败就让 yx_init 整体失败：
    // 一个连不上库的 ctx 没有任何方法能正常工作，不如在入口直接报错。
    ctx->core.openDatabase();
    yinxia::util::logInfo("core: 已启动，dbPath=" + ctx->core.paths.dbPath);
    // TODO：线程池 / EventBus 的初始化随 §14.1 的线程模型落地后补在这里。
    return ctx.release();
  } catch (const std::exception& e) {
    // 这里**不**记日志：失败的多半是 openDatabase，而日志刚装上没两行，
    // 真正的诊断信息已经在 *err 里交给调用方了。
    if (installedLogging) yinxia::util::shutdownLogging();
    if (err) *err = dupCString(e.what());
    return nullptr;
  }
}

extern "C" void yx_shutdown(yx_ctx* ctx) {
  if (ctx == nullptr) return;
  const bool ownsLogging = ctx->ownsLogging;
  // 先析构 ctx（它的后台线程可能还在写日志），再卸日志。
  delete ctx;
  if (ownsLogging) yinxia::util::shutdownLogging();
}

extern "C" char* yx_call(yx_ctx* ctx, const char* method, const char* args_json) {
  Json envelope;
  if (ctx == nullptr || method == nullptr) {
    envelope = {{"ok", false},
                {"error", {{"code", "invalid_arg"}, {"message", "invalid_arg: ctx/method is null"}}}};
    return dupCString(yinxia::dumpJson(envelope));
  }
  try {
    auto args = args_json ? Json::parse(args_json) : Json::object();
    auto data = yinxia::core::ffi::dispatch(ctx->core, method, args);
    envelope = {{"ok", true}, {"data", data}};
  } catch (const std::exception& e) {
    // 参数 JSON 本身就坏了，是调用方的问题（§4.4 的 invalid_arg），不是核心内部错。
    const std::string code = dynamic_cast<const Json::parse_error*>(&e) != nullptr
                                 ? std::string("invalid_arg")
                                 : extractErrorCode(e.what());
    envelope = {{"ok", false}, {"error", {{"code", code}, {"message", e.what()}}}};
    // 失败的调用是排查问题时最想看的那一类。成功的不记——`library.tracks.query`
    // 在滚动列表时每秒好几次，记下来只会把有用的行冲走。
    if (yinxia::util::logEnabled(yinxia::util::LogLevel::Warn)) {
      yinxia::util::logWarn(std::string("yx_call ") + method + " 失败 [" + code + "]: " + e.what());
    }
  } catch (...) {
    // §7.4「崩溃」的核心一半：非 std::exception 的未知异常穿过 C ABI 是
    // 未定义行为（进程多半裸死），必须兜住。落一份 core-*.txt 到
    // <dataDir>\crash\（crash_record.h），Dart 侧下次启动的「上次似乎
    // 异常退出了」引导认这个前缀；回 internal 信封让调用方活着收场。
    yinxia::core::ffi::writeCrashRecord(ctx->core.paths.dataDir, method,
                                        "unknown exception (not a std::exception)");
    if (yinxia::util::logEnabled(yinxia::util::LogLevel::Error)) {
      yinxia::util::logError(std::string("yx_call ") + method +
                             " 抛出了非 std::exception 的未知异常，已兜住");
    }
    envelope = {{"ok", false},
                {"error", {{"code", "internal"},
                           {"message", std::string(method) + ": unknown exception"}}}};
  }
  // replace：错误消息里可能带着非 UTF-8 的字节（解析失败时 what() 会引用原文、
  // Windows 的系统错误文本是 GBK）。严格模式的 dump 会抛 type_error.316，
  // 而这里已经在 try 外面了——抛出去就是穿过 C ABI 的 std::terminate。
  return dupCString(yinxia::dumpJson(envelope));
}

extern "C" void yx_string_free(char* s) { std::free(s); }
