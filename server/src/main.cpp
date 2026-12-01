// yinxiad：NAS / 局域网里的同步中枢（design.md §6.7 / §6.8 / §17）。
//
//   yinxiad [--data <dir>] [--port 8720] [--bind 0.0.0.0] [--music <dir>] [--pair] [--web <dir>]
//
//   --data   数据目录（库文件、日志、已配对设备）；缺省 ./yinxia-data
//   --music  音乐目录（可选）：登记为库根并在启动时扫一遍——服务器自己有库，
//            才能解析别的设备推过来的收藏 / 歌单项（§5.1 三级匹配）
//   --pair   启动时签发一个配对码打到终端（5 分钟有效；之后也可随时
//            POST /api/v1/pair/start 再要）
//   --web    静态资源目录（将来的 Flutter Web 前端），有就挂到 /
//
// 只在局域网内用：DS712+ 的 DSM 6.2 已 EOL，禁止暴露到公网（requirements §8.6）。
// v1 不带 TLS——客户端走 http://，出门在外由用户自己接 VPN。
#include <cstdio>
#include <filesystem>
#include <iostream>
#include <string>

#include "httplib.h"
#include "http_server.h"
#include "pairing_store.h"
#include "ffi/dispatch.h"
#include "util/json.h"
#include "util/log.h"
#include "yx/context.h"

#ifndef YINXIA_VERSION
#define YINXIA_VERSION "dev"
#endif

namespace {

struct Args {
  std::string dataDir = "yinxia-data";
  std::string bind = "0.0.0.0";
  std::string music;
  std::string web;
  int port = 8720;
  bool pair = false;
};

void usage() {
  std::cout << "yinxiad " << YINXIA_VERSION << "\n"
            << "用法: yinxiad [--data <dir>] [--port 8720] [--bind 0.0.0.0]\n"
            << "              [--music <dir>] [--pair] [--web <dir>]\n";
}

bool parseArgs(int argc, char** argv, Args& out) {
  for (int i = 1; i < argc; ++i) {
    std::string a = argv[i];
    auto next = [&](std::string& into) { return i + 1 < argc && (into = argv[++i], true); };
    if (a == "--help" || a == "-h") return false;
    if (a == "--data") { if (!next(out.dataDir)) return false; }
    else if (a == "--bind") { if (!next(out.bind)) return false; }
    else if (a == "--music") { if (!next(out.music)) return false; }
    else if (a == "--web") { if (!next(out.web)) return false; }
    else if (a == "--port") {
      std::string p;
      if (!next(p)) return false;
      try { out.port = std::stoi(p); } catch (const std::exception&) { return false; }
    } else if (a == "--pair") out.pair = true;
    else return false;
  }
  return out.port > 0 && out.port < 65536;
}

} // namespace

int main(int argc, char** argv) {
  Args args;
  if (!parseArgs(argc, argv, args)) {
    usage();
    return 2;
  }
  std::error_code ec;
  std::filesystem::create_directories(args.dataDir, ec);
  if (ec) {
    std::cerr << "建不了数据目录 " << args.dataDir << ": " << ec.message() << "\n";
    return 1;
  }

  yinxia::util::LogConfig logConfig;
  logConfig.dir = std::filesystem::path(args.dataDir) / "logs";
  yinxia::util::initLogging(logConfig);

  yinxia::core::CoreContext ctx;
  ctx.paths.dataDir = args.dataDir;
  ctx.paths.dbPath = (std::filesystem::path(args.dataDir) / "yinxia.db").string();
  try {
    ctx.openDatabase();
  } catch (const std::exception& e) {
    std::cerr << "打不开库: " << e.what() << "\n";
    return 1;
  }

  if (!args.music.empty()) {
    try {
      auto root = yinxia::core::ffi::dispatch(ctx, "library.addRoot", yinxia::Json{{"path", args.music}});
      std::string rootId = root.value("rootId", std::string());
      if (!rootId.empty()) {
        yinxia::core::ffi::dispatch(ctx, "library.scan.start", yinxia::Json{{"rootIds", {rootId}}});
        std::cout << "音乐目录 " << args.music << " 已登记，正在后台扫描" << std::endl;
      }
    } catch (const std::exception& e) {
      std::cerr << "登记音乐目录失败: " << e.what() << "\n";
    }
  }

  yinxia::server::PairingStore store((std::filesystem::path(args.dataDir) / "paired-devices.json").string());
  yinxia::server::ServerOptions opts;
  opts.version = YINXIA_VERSION;

  httplib::Server svr;
  yinxia::server::registerRoutes(svr, ctx, store, opts);
  if (!args.web.empty() && std::filesystem::is_directory(args.web)) {
    svr.set_mount_point("/", args.web);
  }
  // listen() 会一直阻塞，stdout 的缓冲在它返回前没人刷——配对码必须用 endl
  // 立刻落到终端，不然用户对着空屏幕等。
  if (args.pair) {
    std::cout << "配对码: " << store.issueCode(yinxia::core::CoreContext::nowMs())
              << "（5 分钟内有效）" << std::endl;
  }
  std::cout << "yinxiad " << YINXIA_VERSION << " 监听 http://" << args.bind << ":" << args.port
            << "  数据目录 " << args.dataDir << std::endl;
  if (!svr.listen(args.bind, args.port)) {
    std::cerr << "监听失败（端口被占用？）\n";
    return 1;
  }
  return 0;
}
