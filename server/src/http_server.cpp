#include "http_server.h"

#include <chrono>
#include <filesystem>
#include <stdexcept>
#include <string>
#include <vector>

#include "httplib.h"
#include "pairing_store.h"
#include "sync/apply.h"
#include "sync/change.h"
#include "sync/pull.h"
#include "yx/context.h"
#include "ffi/dispatch.h"
#include "util/json.h"
#include "util/log.h"

namespace yinxia::server {
namespace {

using yinxia::Json;

int64_t nowMs() {
  return std::chrono::duration_cast<std::chrono::milliseconds>(
             std::chrono::system_clock::now().time_since_epoch())
      .count();
}

void sendJson(httplib::Response& res, int status, const Json& j) {
  res.status = status;
  res.set_content(j.dump(), "application/json");
}

void sendError(httplib::Response& res, int status, const std::string& message) {
  sendJson(res, status, Json{{"error", message}});
}

// 空 body 当空对象；坏 JSON 报 400。
Json parseBody(const httplib::Request& req, httplib::Response& res) {
  if (req.body.empty()) return Json::object();
  try {
    auto j = Json::parse(req.body);
    if (!j.is_object()) throw std::runtime_error("not an object");
    return j;
  } catch (const std::exception& e) {
    sendError(res, 400, std::string("bad json: ") + e.what());
    return Json();
  }
}

int64_t paramInt(const httplib::Request& req, const char* name, int64_t fallback) {
  if (!req.has_param(name)) return fallback;
  try {
    return std::stoll(req.get_param_value(name));
  } catch (const std::exception&) {
    return fallback;
  }
}

// 把 core 的 "code: message" 异常翻成 HTTP 状态码。和 ffi_api.cpp 的
// extractErrorCode 同一套前缀。
int statusFor(const std::string& what) {
  if (what.rfind("invalid_arg:", 0) == 0) return 400;
  if (what.rfind("not_found:", 0) == 0) return 404;
  return 500;
}

// 原文件按 mmap 挂进去、自己设 content provider（长度已知）。不用 httplib 的
// set_file_content：它在 httplib 0.18.3 里把「换算成 provider」放在 Range 校验**之后**，
// 校验时 content_length 还是 0，任何 Range 都 416（L2 断点续传冒烟抓的，
// test_yinxiad 的 stream 用例盯着）。httplib 自己的 content provider 路径是先校验
// 再按 offset/length 回调，所以 Range / 206 在这里是对的。
void serveFile(httplib::Response& res, const std::string& path) {
  auto mm = std::make_shared<httplib::detail::mmap>(path.c_str());
  if (!mm->is_open()) {
    sendError(res, 404, "track not found");
    return;
  }
  res.set_content_provider(
      mm->size(), httplib::detail::find_content_type(path, {}, "application/octet-stream"),
      [mm](size_t offset, size_t length, httplib::DataSink& sink) {
        return sink.write(mm->data() + offset, length);
      });
}

// library.tracks.get → 绝对路径（root.path + track.path）。那个方法回的是
// `{track: {...}}`，曲目在 "track" 键下面——首版直接在最外层找 path，L2 的
// /stream 永远 404（2026-12-01 真机冒烟抓的）。
std::optional<std::string> resolveTrackPath(core::CoreContext& ctx, const std::string& id) {
  auto track = core::ffi::dispatch(ctx, "library.tracks.get", Json{{"id", id}});
  if (!track.is_object() || !track.contains("track") || !track.at("track").is_object()) {
    return std::nullopt;
  }
  const Json& t = track.at("track");
  std::string rootId = t.value("rootId", std::string());
  std::string rel = t.value("path", std::string());
  if (rootId.empty()) return std::nullopt;
  auto roots = core::ffi::dispatch(ctx, "library.roots", Json::object());
  for (const auto& r : roots.value("items", Json::array())) {
    if (r.value("id", std::string()) == rootId) {
      if (r.value("kind", std::string("local")) != "local") return std::nullopt;
      std::filesystem::path p(r.value("path", std::string()));
      p /= std::filesystem::path(rel);
      return p.string();
    }
  }
  return std::nullopt;
}

} // namespace

void registerRoutes(httplib::Server& svr,
                    core::CoreContext& ctx,
                    PairingStore& store,
                    const ServerOptions& opts) {
  // 统一鉴权：health / pair/* 公开，其余 /api/ 要 Bearer token。
  svr.set_pre_routing_handler([&store](const httplib::Request& req, httplib::Response& res) {
    if (req.path.rfind("/api/", 0) != 0) return httplib::Server::HandlerResponse::Unhandled;
    const bool isPublic = req.path == "/api/v1/health" || req.path.rfind("/api/v1/pair/", 0) == 0;
    if (isPublic) return httplib::Server::HandlerResponse::Unhandled;
    std::string auth = req.get_header_value("Authorization");
    const std::string prefix = "Bearer ";
    if (auth.size() > prefix.size() && auth.compare(0, prefix.size(), prefix) == 0 &&
        store.verify(std::string_view(auth).substr(prefix.size()))) {
      return httplib::Server::HandlerResponse::Unhandled;
    }
    sendError(res, 401, "unauthorized");
    return httplib::Server::HandlerResponse::Handled;
  });

  // opts 是按引用进来的参数，lambda 里只能按值抓它里面的东西。
  const std::string version = opts.version;
  const std::string fingerprint = opts.fingerprint;
  svr.Get("/api/v1/health", [&ctx, version, fingerprint](const httplib::Request&, httplib::Response& res) {
    Json out{{"status", "ok"}, {"name", "yinxiad"}, {"version", version}};
    try {
      auto stats = core::ffi::dispatch(ctx, "library.stats", Json::object());
      out["tracks"] = stats.value("tracks", int64_t{0});
    } catch (const std::exception&) {
      out["tracks"] = 0;
    }
    // health 也报指纹：客户端可以在配对前先看一眼（明文 HTTP 时是空串）。
    out["fingerprint"] = fingerprint;
    sendJson(res, 200, out);
  });

  svr.Post("/api/v1/pair/start", [&store](const httplib::Request&, httplib::Response& res) {
    auto code = store.issueCode(nowMs());
    sendJson(res, 200, Json{{"code", code}, {"expiresInSec", 300}});
  });

  svr.Post("/api/v1/pair/confirm",
           [&store, fingerprint](const httplib::Request& req, httplib::Response& res) {
             auto body = parseBody(req, res);
             if (res.status == 400) return;
             std::string code = body.value("code", std::string());
             std::string name = body.value("deviceName", std::string("未命名"));
             if (code.empty()) {
               sendError(res, 400, "code is required");
               return;
             }
             auto token = store.confirm(code, name, nowMs());
             if (!token) {
               sendError(res, 403, "配对码不对或已过期");
               return;
             }
             yinxia::util::logInfo("yinxiad: paired device " + name);
             sendJson(res, 200, Json{{"token", *token}, {"fingerprint", fingerprint}});
           });

  svr.Get("/api/v1/sync/pull", [&ctx](const httplib::Request& req, httplib::Response& res) {
    int64_t cursor = paramInt(req, "cursor", 0);
    int64_t limit = paramInt(req, "limit", 500);
    std::string exclude = req.has_param("excludeDevice") ? req.get_param_value("excludeDevice") : "";
    try {
      std::lock_guard<std::mutex> lock(ctx.dbMutex());
      auto pulled = sync::pullChanges(ctx.db(), cursor, limit, {}, exclude);
      Json changes = Json::array();
      for (const auto& c : pulled.changes) changes.push_back(sync::changeToJson(c));
      sendJson(res, 200, Json{{"changes", std::move(changes)},
                              {"nextSeq", pulled.nextSeq},
                              {"latestSeq", pulled.latestSeq}});
    } catch (const std::invalid_argument& e) {
      sendError(res, 400, e.what());
    }
  });

  svr.Post("/api/v1/sync/push", [&ctx](const httplib::Request& req, httplib::Response& res) {
    auto body = parseBody(req, res);
    if (res.status == 400) return;
    if (!body.contains("changes") || !body.at("changes").is_array()) {
      sendError(res, 400, "changes must be an array");
      return;
    }
    std::vector<sync::Change> changes;
    try {
      for (const auto& j : body.at("changes")) changes.push_back(sync::changeFromJson(j));
    } catch (const std::exception& e) {
      sendError(res, 400, e.what());
      return;
    }
    // 服务器模式：赢了 / 新增的变更回声进本机 change_log，别的客户端才拉得到。
    sync::ApplyOptions opts;
    opts.echoToLog = true;
    opts.serverMode = true;
    std::lock_guard<std::mutex> lock(ctx.dbMutex());
    auto report = sync::applyChanges(ctx.db(), changes, opts);
    Json results = Json::array();
    for (const auto& o : report.outcomes) {
      Json r{{"index", o.index}, {"entityId", o.entityId}, {"status", sync::toString(o.status)}};
      if (o.status == sync::ApplyStatus::kFailed) r["error"] = o.error;
      results.push_back(std::move(r));
    }
    sendJson(res, 200, Json{{"applied", report.applied},
                            {"stale", report.stale},
                            {"duplicate", report.duplicate},
                            {"unresolved", report.unresolved},
                            {"failed", report.failed},
                            {"results", std::move(results)}});
  });

  svr.Get("/api/v1/tracks", [&ctx](const httplib::Request& req, httplib::Response& res) {
    try {
      // dispatch 自己会拿 dbMutex（§4.5），外面不能再套一层——非递归锁会死锁。
      auto data = core::ffi::dispatch(ctx, "library.tracks.query",
                                      Json{{"offset", paramInt(req, "offset", 0)},
                                           {"limit", paramInt(req, "limit", 200)}});
      sendJson(res, 200, data);
    } catch (const std::exception& e) {
      sendError(res, statusFor(e.what()), e.what());
    }
  });

  svr.Get(R"(/api/v1/tracks/([^/]+)/stream)",
          [&ctx](const httplib::Request& req, httplib::Response& res) {
            std::optional<std::string> path;
            try {
              path = resolveTrackPath(ctx, req.matches[1].str());
            } catch (const std::exception& e) {
              sendError(res, statusFor(e.what()), e.what());
              return;
            }
            if (!path || !std::filesystem::is_regular_file(*path)) {
              sendError(res, 404, "track not found");
              return;
            }
            serveFile(res, *path);
          });

  svr.Get("/api/v1/devices", [&store](const httplib::Request&, httplib::Response& res) {
    Json arr = Json::array();
    for (const auto& d : store.devices()) {
      arr.push_back(Json{{"token", d.token}, {"name", d.name}, {"pairedAt", d.pairedAt}});
    }
    sendJson(res, 200, Json{{"devices", std::move(arr)}});
  });

  svr.Delete(R"(/api/v1/devices/([^/]+))",
             [&store](const httplib::Request& req, httplib::Response& res) {
               if (!store.revoke(req.matches[1].str())) {
                 sendError(res, 404, "device not found");
                 return;
               }
               sendJson(res, 200, Json{{"ok", true}});
             });
}

} // namespace yinxia::server
