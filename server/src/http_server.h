#pragma once
#include <string>

namespace httplib {
class Server;
}

namespace yinxia::core {
class CoreContext;
}

namespace yinxia::server {

struct PairingStore;

struct ServerOptions {
  std::string version = "0.1.0";

  /// TLS 证书的 SHA-256 指纹（冒号分隔大写），`--tls` 启动时由 tls.h 算出。
  /// 配对响应原样带给客户端，客户端固定它（design.md §6.7 的 `{token,fingerprint}`）。
  /// 空 = 这次没走 TLS（明文 HTTP），响应里 fingerprint 也是空串。
  std::string fingerprint;
};

// design.md §17.2 的路由表（已实现的那几条）+ 统一鉴权。不含 main / listen，
// 用例拿它对着一个临时端口的 httplib::Server 跑。
//
//   GET    /api/v1/health                 存活探测（公开）
//   POST   /api/v1/pair/start             签发配对码（公开；局域网限定是部署前提）
//   POST   /api/v1/pair/confirm           {code, deviceName} → {token}（公开，凭码）
//   GET    /api/v1/sync/pull?cursor&limit&excludeDevice  → {changes, nextSeq, latestSeq}
//   POST   /api/v1/sync/push              {changes} → apply 报告（echo 模式）
//   GET    /api/v1/tracks                 library.tracks.query 透传（分页查询，给将来的 Web 前端）
//   GET    /api/v1/tracks/:id/stream      原文件，支持 Range（§8.4 L2 的种子）
//   GET    /api/v1/devices                已配对设备
//   DELETE /api/v1/devices/:token         吊销
//
// 除 health / pair/* 之外都要 `Authorization: Bearer <token>`。
void registerRoutes(httplib::Server& svr,
                    core::CoreContext& ctx,
                    PairingStore& store,
                    const ServerOptions& opts = {});

} // namespace yinxia::server
