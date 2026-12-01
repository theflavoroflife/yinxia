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
//   --tls    走 HTTPS：首次启动自签一张证书（<dataDir>/cert.pem + key.pem，10 年），
//            把 SHA-256 指纹打在终端上，客户端配对时固定它（requirements §8.6）。
//            要编译时找到 OpenSSL（CMake 的 YINXIA_SERVER_TLS），否则报错退出。
//   --name   mDNS 广播时显示的名字（缺省 yinxiad）；--no-mdns 关掉广播
//            （design.md §6.8：客户端设置页「发现的同步服务器」靠它）。
//
// 只在局域网内用：DS712+ 的 DSM 6.2 已 EOL，禁止暴露到公网（requirements §8.6）。
// 不带 --tls 就是明文 HTTP——客户端填 http:// 地址，出门在外由用户自己接 VPN。
#include <cctype>
#include <cctype>
#include <cstdio>
#include <filesystem>
#include <fstream>
#include <iostream>
#include <iterator>
#include <memory>
#include <string>

#include "httplib.h"
#include "http_server.h"
#include "mdns.h"
#include "pairing_store.h"
#include "ffi/dispatch.h"
#include "tls.h"
#include "util/json.h"
#include "util/log.h"
#include "yx/context.h"

#ifdef YINXIA_HAVE_OPENSSL
#include <openssl/bio.h>
#include <openssl/evp.h>
#include <openssl/pem.h>
#include <openssl/x509.h>
#endif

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
  bool tls = false;
  bool noMdns = false;
  std::string name = "yinxiad";
};

void usage() {
  std::cout << "yinxiad " << YINXIA_VERSION << "\n"
            << "用法: yinxiad [--data <dir>] [--port 8720] [--bind 0.0.0.0]\n"
            << "              [--music <dir>] [--pair] [--tls] [--web <dir>]\n"
            << (yinxia::server::tlsAvailable() ? "" : "（这个构建没带 TLS：--tls 不可用）\n");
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
    else if (a == "--tls") out.tls = true;
    else if (a == "--no-mdns") out.noMdns = true;
    else if (a == "--name") { if (!next(out.name)) return false; }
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

  // Server / SSLServer 同一个基类，路由注册不区分。TLS 走 OpenSSL
  // （httplib 的 CPPHTTPLIB_OPENSSL_SUPPORT），证书从内存加载——httplib 的
  // 路径版构造函数走 fopen(narrow)，中文数据目录会打不开。
  std::unique_ptr<httplib::Server> svr;
  std::string scheme = "http";
  if (args.tls) {
    if (!yinxia::server::tlsAvailable()) {
      std::cerr << "这个 yinxiad 构建没带 TLS（编译时没找到 OpenSSL），去掉 --tls 用 http://。\n";
      return 1;
    }
    std::string err;
    auto certPath = std::filesystem::path(args.dataDir) / "cert.pem";
    auto keyPath = std::filesystem::path(args.dataDir) / "key.pem";
    if (!yinxia::server::ensureSelfSignedCert(certPath, keyPath, err)) {
      std::cerr << "生成自签证书失败: " << err << "\n";
      return 1;
    }
    auto fp = yinxia::server::certificateFingerprint(certPath);
    if (!fp) {
      std::cerr << "算证书指纹失败: " << certPath << "\n";
      return 1;
    }
    opts.fingerprint = *fp;
#ifdef YINXIA_HAVE_OPENSSL
    // 把 PEM 读成 X509 / EVP_PKEY 交给 SSLServer 的内存版构造函数。BIO_new_mem_buf
    // 不拷贝、只记指针：PEM 文本得活在它的使用期之内。
    auto load = [](const std::filesystem::path& p) {
      std::ifstream in(p, std::ios::binary);
      return std::string((std::istreambuf_iterator<char>(in)), std::istreambuf_iterator<char>());
    };
    std::string certPem = load(certPath);
    std::string keyPem = load(keyPath);
    std::unique_ptr<BIO, decltype(&BIO_free)> cbio(
        BIO_new_mem_buf(certPem.data(), static_cast<int>(certPem.size())), &BIO_free);
    std::unique_ptr<BIO, decltype(&BIO_free)> kbio(
        BIO_new_mem_buf(keyPem.data(), static_cast<int>(keyPem.size())), &BIO_free);
    X509* cert = PEM_read_bio_X509(cbio.get(), nullptr, nullptr, nullptr);
    EVP_PKEY* key = PEM_read_bio_PrivateKey(kbio.get(), nullptr, nullptr, nullptr);
    if (!cert || !key) {
      std::cerr << "读证书 / 私钥失败（" << certPath << "）\n";
      X509_free(cert);
      EVP_PKEY_free(key);
      return 1;
    }
    auto* ssl = new httplib::SSLServer(cert, key);
    // SSL_CTX_use_certificate / use_PrivateKey 各自 up_ref 了一份，我们这两份
    // 引用用完就还（即使上面失败）。
    X509_free(cert);
    EVP_PKEY_free(key);
    if (!ssl->is_valid()) {
      std::cerr << "TLS 初始化失败（OpenSSL）\n";
      delete ssl;
      return 1;
    }
    svr.reset(ssl);
    scheme = "https";
#else
    std::cerr << "unreachable: tlsAvailable() 为 true 却没有 YINXIA_HAVE_OPENSSL\n";
    return 1;
#endif
  } else {
    svr = std::make_unique<httplib::Server>();
  }
  yinxia::server::registerRoutes(*svr, ctx, store, opts);
  if (!args.web.empty() && std::filesystem::is_directory(args.web)) {
    svr->set_mount_point("/", args.web);
  }
  // listen() 会一直阻塞，stdout 的缓冲在它返回前没人刷——配对码 / 指纹必须用
  // endl 立刻落到终端，不然用户对着空屏幕等。
  if (args.pair) {
    std::cout << "配对码: " << store.issueCode(yinxia::core::CoreContext::nowMs())
              << "（5 分钟内有效）" << std::endl;
  }
  if (args.tls) {
    std::cout << "证书指纹（客户端配对时会固定它）:\n  " << opts.fingerprint << std::endl;
  }
  std::cout << "yinxiad " << YINXIA_VERSION << " 监听 " << scheme << "://" << args.bind << ":"
            << args.port << "  数据目录 " << args.dataDir << std::endl;

  // mDNS（design.md §6.8）：客户端在局域网里自动发现这台机器。实例 id 用指纹
  // 前 8 位（没 TLS 就全是 0），客户端在列表里看到的就是它。
  std::unique_ptr<yinxia::server::MdnsResponder> mdns;
  if (!args.noMdns) {
    yinxia::server::MdnsInstance inst;
    std::string id;
    for (char c : opts.fingerprint) {
      if (c != ':') id += static_cast<char>(std::tolower(static_cast<unsigned char>(c)));
    }
    if (id.size() < 8) id = "00000000";
    inst.id = id.substr(0, 8);
    inst.name = args.name;
    inst.version = YINXIA_VERSION;
    inst.port = args.port;
    inst.tls = args.tls;
    inst.fingerprint = opts.fingerprint;
    mdns = std::make_unique<yinxia::server::MdnsResponder>(std::move(inst));
    if (mdns->start()) {
      std::cout << "mDNS: yinxiad-" << mdns->id() << "._yinxia._tcp.local 已广播"
                << std::endl;
    } else {
      std::cerr << "mDNS: 5353 端口绑不上（别的 mDNS 程序占着？），客户端要手填地址"
                << std::endl;
      mdns.reset();
    }
  }

  const bool listening = svr->listen(args.bind, args.port);
  mdns.reset();
  if (!listening) {
    std::cerr << "监听失败（端口被占用？）\n";
    return 1;
  }
  return 0;
}
