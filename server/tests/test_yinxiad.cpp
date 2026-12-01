// yinxiad 的 HTTP 契约（design.md §17.2）：起一个真的 httplib::Server 在回环地址的
// 临时端口上，拿 httplib::Client 打。对面的 Dart 客户端（HttpSyncServer）按同一
// 契约写的——两边改路由要一起改。
//
// 注意：TEST_CASE 名字一律 ASCII（design.md §16.7 第 4 条踩坑记录）。
#include <catch2/catch_test_macros.hpp>

#include <atomic>
#include <filesystem>
#include <string>
#include <thread>

#include "httplib.h"
#include "http_server.h"
#include "../../core/tests/audio_fixture.h"
#include "yx/context.h"
#include "db/repo_roots.h"
#include "ffi/dispatch.h"
#include "ffi/dispatch.h"
#include "pairing_store.h"
#include "tls.h"
#include "util/json.h"
#include "yx/context.h"

using yinxia::Json;

namespace {

std::atomic<int> g_counter{0};

struct TempDir {
  std::filesystem::path path;
  TempDir() {
    path = std::filesystem::temp_directory_path() /
           ("yinxia-server-test-" + std::to_string(g_counter.fetch_add(1)) + "-" +
            std::to_string(reinterpret_cast<uintptr_t>(this)));
    std::error_code ec;
    std::filesystem::remove_all(path, ec);
    std::filesystem::create_directories(path);
  }
  ~TempDir() {
    std::error_code ec;
    std::filesystem::remove_all(path, ec);
  }
};

// 一个临时数据目录 + 真核心 + 真服务器。成员顺序即析构顺序：先停服务器线程，
// 再拆核心。
struct Fixture {
  TempDir dir;
  yinxia::core::CoreContext ctx;
  yinxia::server::PairingStore store;
  httplib::Server svr;
  int port = 0;
  std::thread thread;

  Fixture()
      : store((dir.path / "paired-devices.json").string()) {
    ctx.paths.dataDir = dir.path.string();
    ctx.paths.dbPath = (dir.path / "yinxia.db").string();
    ctx.openDatabase();
    yinxia::server::ServerOptions opts;
    opts.version = "1.2.3";
    yinxia::server::registerRoutes(svr, ctx, store, opts);
    port = svr.bind_to_any_port("127.0.0.1");
    thread = std::thread([this] { svr.listen_after_bind(); });
  }
  ~Fixture() {
    svr.stop();
    thread.join();
  }
};

httplib::Headers bearer(const std::string& token) { return {{"Authorization", "Bearer " + token}}; }

const std::string kJson = "application/json";

// 配对一轮，返回 token。
std::string pair(httplib::Client& cli) {
  auto start = cli.Post("/api/v1/pair/start");
  REQUIRE(start);
  REQUIRE(start->status == 200);
  std::string code = Json::parse(start->body).at("code");
  auto res = cli.Post("/api/v1/pair/confirm",
                      Json{{"code", code}, {"deviceName", "客厅"}}.dump(), kJson);
  REQUIRE(res);
  REQUIRE(res->status == 200);
  return Json::parse(res->body).at("token").get<std::string>();
}

} // namespace

TEST_CASE("yinxiad: health is public, everything else needs a token", "[server]") {
  Fixture f;
  httplib::Client cli("127.0.0.1", f.port);

  auto res = cli.Get("/api/v1/health");
  REQUIRE(res);
  CHECK(res->status == 200);
  auto j = Json::parse(res->body);
  CHECK(j["status"] == "ok");
  CHECK(j["name"] == "yinxiad");
  CHECK(j["version"] == "1.2.3");

  res = cli.Get("/api/v1/sync/pull?cursor=0");
  REQUIRE(res);
  CHECK(res->status == 401);
  res = cli.Get("/api/v1/sync/pull", bearer("nope"));
  REQUIRE(res);
  CHECK(res->status == 401);
  res = cli.Get("/api/v1/devices");
  REQUIRE(res);
  CHECK(res->status == 401);
}

TEST_CASE("yinxiad: pairing hands out a one-shot code and a token", "[server]") {
  Fixture f;
  httplib::Client cli("127.0.0.1", f.port);

  auto start = cli.Post("/api/v1/pair/start");
  REQUIRE(start);
  REQUIRE(start->status == 200);
  auto sj = Json::parse(start->body);
  REQUIRE(sj["code"].is_string());
  CHECK(sj["code"].get<std::string>().size() == 6);
  CHECK(sj["expiresInSec"] == 300);
  std::string code = sj["code"];

  auto wrong = cli.Post("/api/v1/pair/confirm",
                        Json{{"code", "000000"}, {"deviceName", "x"}}.dump(), kJson);
  REQUIRE(wrong);
  CHECK(wrong->status == 403);
  CHECK(Json::parse(wrong->body)["error"] == "配对码不对或已过期");

  auto bad = cli.Post("/api/v1/pair/confirm", "{not json", kJson);
  REQUIRE(bad);
  CHECK(bad->status == 400);
  auto missing = cli.Post("/api/v1/pair/confirm", "{}", kJson);
  REQUIRE(missing);
  CHECK(missing->status == 400);

  auto ok = cli.Post("/api/v1/pair/confirm",
                     Json{{"code", code}, {"deviceName", "客厅"}}.dump(), kJson);
  REQUIRE(ok);
  REQUIRE(ok->status == 200);
  std::string token = Json::parse(ok->body).at("token");
  CHECK(token.size() == 32);

  // 配对码一次性。
  auto again = cli.Post("/api/v1/pair/confirm",
                        Json{{"code", code}, {"deviceName", "x"}}.dump(), kJson);
  REQUIRE(again);
  CHECK(again->status == 403);

  auto pull = cli.Get("/api/v1/sync/pull?cursor=0", bearer(token));
  REQUIRE(pull);
  CHECK(pull->status == 200);
  auto pj = Json::parse(pull->body);
  CHECK(pj["changes"].is_array());
  CHECK(pj["nextSeq"] == 0);
}

TEST_CASE("yinxiad: push relays into the log and pull serves it back", "[server]") {
  Fixture f;
  httplib::Client cli("127.0.0.1", f.port);
  auto token = pair(cli);

  Json change = {
      {"entity", "playlists"}, {"entityId", "p-1"}, {"op", "upsert"}, {"rev", 0},
      {"updatedAt", 1000}, {"deviceId", "dev-a"},
      {"payload", {{"id", "p-1"}, {"name", "Road"}, {"sortKey", "A0"}, {"createdAt", 1000}}}};
  auto push = cli.Post("/api/v1/sync/push", bearer(token), Json{{"changes", {change}}}.dump(), kJson);
  REQUIRE(push);
  REQUIRE(push->status == 200);
  auto rj = Json::parse(push->body);
  CHECK(rj["applied"] == 1);
  CHECK(rj["failed"] == 0);
  CHECK(rj["results"].size() == 1);
  CHECK(rj["results"][0]["status"] == "applied");

  // 同一条再推：重复，不多记。
  push = cli.Post("/api/v1/sync/push", bearer(token), Json{{"changes", {change}}}.dump(), kJson);
  REQUIRE(push);
  CHECK(Json::parse(push->body)["duplicate"] == 1);

  auto pull = cli.Get("/api/v1/sync/pull?cursor=0", bearer(token));
  REQUIRE(pull);
  auto pj = Json::parse(pull->body);
  REQUIRE(pj["changes"].size() == 1);
  CHECK(pj["changes"][0]["entity"] == "playlists");
  CHECK(pj["changes"][0]["deviceId"] == "dev-a");
  CHECK(pj["nextSeq"] == 1);
  CHECK(pj["latestSeq"] == 1);

  // 推送方自己拉的时候按 device_id 排除，省掉刚推的。
  pull = cli.Get("/api/v1/sync/pull?cursor=0&excludeDevice=dev-a", bearer(token));
  REQUIRE(pull);
  CHECK(Json::parse(pull->body)["changes"].size() == 0);

  // 服务器自己也是库：歌单真的在它的表里。
  auto tracks = cli.Get("/api/v1/tracks?limit=5", bearer(token));
  REQUIRE(tracks);
  CHECK(tracks->status == 200);
  CHECK(Json::parse(tracks->body)["items"].is_array());

  // 参数校验翻成 400。
  auto badShape = cli.Post("/api/v1/sync/push", bearer(token), R"({"changes":[{"entity":"x"}]})", kJson);
  REQUIRE(badShape);
  CHECK(badShape->status == 400);
  auto noArray = cli.Post("/api/v1/sync/push", bearer(token), R"({"changes":"nope"})", kJson);
  REQUIRE(noArray);
  CHECK(noArray->status == 400);
  auto badLimit = cli.Get("/api/v1/sync/pull?cursor=0&limit=0", bearer(token));
  REQUIRE(badLimit);
  CHECK(badLimit->status == 400);
  auto badCursor = cli.Get("/api/v1/sync/pull?cursor=-1", bearer(token));
  REQUIRE(badCursor);
  CHECK(badCursor->status == 400);
}

TEST_CASE("yinxiad: paired devices can be listed and revoked", "[server]") {
  Fixture f;
  httplib::Client cli("127.0.0.1", f.port);
  auto token = pair(cli);

  auto list = cli.Get("/api/v1/devices", bearer(token));
  REQUIRE(list);
  REQUIRE(list->status == 200);
  auto devices = Json::parse(list->body)["devices"];
  REQUIRE(devices.size() == 1);
  CHECK(devices[0]["token"] == token);
  CHECK(devices[0]["name"] == "客厅");

  auto del = cli.Delete("/api/v1/devices/" + token, bearer(token));
  REQUIRE(del);
  CHECK(del->status == 200);
  auto pull = cli.Get("/api/v1/sync/pull?cursor=0", bearer(token));
  REQUIRE(pull);
  CHECK(pull->status == 401);
  auto again = cli.Delete("/api/v1/devices/" + token, bearer(token));
  REQUIRE(again);
  CHECK(again->status == 401); // token 已吊销，鉴权先拦下
}

TEST_CASE("pairing store: codes expire, tokens persist across restarts", "[server]") {
  TempDir dir;
  auto file = (dir.path / "paired-devices.json").string();
  yinxia::server::PairingStore a(file);
  std::string code = a.issueCode(1000, 5000);
  CHECK(code.size() == 6);
  CHECK(a.codeValid(code, 5999));
  CHECK_FALSE(a.codeValid(code, 6000));
  CHECK_FALSE(a.codeValid("000000", 3000));

  auto token = a.confirm(code, "pc", 2000);
  REQUIRE(token.has_value());
  CHECK(a.verify(*token));
  CHECK_FALSE(a.codeValid(code, 2001)); // 一次性

  yinxia::server::PairingStore b(file);
  CHECK(b.verify(*token));
  REQUIRE(b.devices().size() == 1);
  CHECK(b.devices()[0].name == "pc");
  CHECK(b.revoke(*token));
  CHECK_FALSE(b.revoke(*token));
  yinxia::server::PairingStore c(file);
  CHECK_FALSE(c.verify(*token));
}

#ifdef YINXIA_HAVE_OPENSSL
// TLS（requirements §8.6）：编译时找到 OpenSSL 才有；开发机的 MinGW 没带，靠 CI
// （windows.yml 装了 ucrt64 的 openssl，server.yml 在 Linux 上）跑这一条。

TEST_CASE("yinxiad: --tls serves HTTPS with a self-signed cert and reports its fingerprint",
          "[server][tls]") {
  namespace fs = std::filesystem;
  TempDir dir;
  auto cert = dir.path / "cert.pem";
  auto key = dir.path / "key.pem";
  REQUIRE(yinxia::server::tlsAvailable());

  std::string err;
  REQUIRE(yinxia::server::ensureSelfSignedCert(cert, key, err));
  REQUIRE(fs::exists(cert));
  REQUIRE(fs::exists(key));
  auto fp = yinxia::server::certificateFingerprint(cert);
  REQUIRE(fp.has_value());
  CHECK(fp->size() == 32 * 3 - 1); // 32 字节，冒号分隔
  CHECK(fp->substr(0, 3).find_first_not_of("0123456789ABCDEF:") == std::string::npos);

  // 两个文件都在：不动。
  auto before = fs::last_write_time(cert);
  REQUIRE(yinxia::server::ensureSelfSignedCert(cert, key, err));
  CHECK(fs::last_write_time(cert) == before);
  CHECK(yinxia::server::certificateFingerprint(cert) == fp);

  // 只剩私钥：全部重生成，指纹变。
  fs::remove(cert);
  REQUIRE(yinxia::server::ensureSelfSignedCert(cert, key, err));
  auto fp2 = yinxia::server::certificateFingerprint(cert);
  REQUIRE(fp2.has_value());
  CHECK(*fp2 != *fp);

  // 真起一个 SSLServer：health 和配对都带指纹，之后的请求走 TLS。
  TempDir dataDir;
  yinxia::core::CoreContext ctx;
  ctx.paths.dataDir = dataDir.path.string();
  ctx.paths.dbPath = (dataDir.path / "yinxia.db").string();
  ctx.openDatabase();
  yinxia::server::PairingStore store((dataDir.path / "paired-devices.json").string());
  yinxia::server::ServerOptions opts;
  opts.version = "9.9.9";
  opts.fingerprint = *fp2;
  httplib::SSLServer svr(cert.string().c_str(), key.string().c_str());
  REQUIRE(svr.is_valid());
  yinxia::server::registerRoutes(svr, ctx, store, opts);
  int port = svr.bind_to_any_port("127.0.0.1");
  REQUIRE(port > 0);
  // 服务器线程用 RAII 收：REQUIRE 中途挂了也要 stop + join，不然 std::thread
  // 析构时 std::terminate，用例就成了 abort 而不是一条清楚的失败。
  struct ServerGuard {
    httplib::Server& svr;
    std::thread thread;
    ServerGuard(httplib::Server& s) : svr(s), thread([this] { svr.listen_after_bind(); }) {}
    ~ServerGuard() {
      svr.stop();
      if (thread.joinable()) thread.join();
    }
  } guard(svr);

  // 必须带 scheme：`Client(host, port)` 那个重载默认 http://，会拿明文去撞 TLS 端口
  // （Linux CI 首跑就是这么挂的）。
  httplib::Client cli("https://127.0.0.1:" + std::to_string(port));
  // 自签证书本来就过不了系统信任链；客户端靠指纹固定（Dart 侧做），这里只验连通。
  cli.enable_server_certificate_verification(false);
  auto res = cli.Get("/api/v1/health");
  INFO("https GET error: " << (res ? std::string("status ") + std::to_string(res->status)
                                   : httplib::to_string(res.error())));
  REQUIRE(res);
  CHECK(res->status == 200);
  auto j = Json::parse(res->body);
  CHECK(j["status"] == "ok");
  CHECK(j["fingerprint"] == *fp2);

  auto start = cli.Post("/api/v1/pair/start");
  REQUIRE(start);
  REQUIRE(start->status == 200);
  std::string code = Json::parse(start->body).at("code");
  auto paired = cli.Post("/api/v1/pair/confirm",
                         Json{{"code", code}, {"deviceName", "pc"}}.dump(), kJson);
  REQUIRE(paired);
  REQUIRE(paired->status == 200);
  auto pj = Json::parse(paired->body);
  CHECK(pj["fingerprint"] == *fp2);
  std::string token = pj.at("token");
  auto pull = cli.Get("/api/v1/sync/pull?cursor=0", bearer(token));
  REQUIRE(pull);
  CHECK(pull->status == 200);
}
#else
TEST_CASE("yinxiad: built without TLS, --tls is refused", "[server][tls]") {
  CHECK_FALSE(yinxia::server::tlsAvailable());
  std::string err;
  CHECK_FALSE(yinxia::server::ensureSelfSignedCert("cert.pem", "key.pem", err));
  CHECK_FALSE(err.empty());
  CHECK_FALSE(yinxia::server::certificateFingerprint("cert.pem").has_value());
}
#endif

TEST_CASE("yinxiad: /tracks/:id/stream serves the original file with auth and Range", "[server][l2]") {
  namespace fs = std::filesystem;
  TempDir dataDir;
  TempDir music;
  // 一段真的 WAV（扫描器要认得出它是音频）。
  yxtest::writeWav(music.path / "01.wav");
  yinxia::core::CoreContext ctx;
  ctx.paths.dataDir = dataDir.path.string();
  ctx.paths.dbPath = (dataDir.path / "yinxia.db").string();
  ctx.openDatabase();
  yinxia::core::ffi::dispatch(ctx, "library.addRoot", Json{{"path", music.path.string()}});
  // 扫描是异步的：等库里出现那一首。
  yinxia::core::ffi::dispatch(ctx, "library.scan.start", Json::object());
  Json trackId;
  for (int i = 0; i < 100; ++i) {
    std::this_thread::sleep_for(std::chrono::milliseconds(50));
    Json items;
    items = yinxia::core::ffi::dispatch(ctx, "library.tracks.query", Json{{"limit", 10}})["items"];
    if (!items.empty()) {
      trackId = items[0]["id"];
      break;
    }
  }
  REQUIRE_FALSE(trackId.is_null());

  yinxia::server::PairingStore store((dataDir.path / "paired-devices.json").string());
  yinxia::server::ServerOptions opts;
  httplib::Server svr;
  yinxia::server::registerRoutes(svr, ctx, store, opts);
  int port = svr.bind_to_any_port("127.0.0.1");
  REQUIRE(port > 0);
  struct Guard {
    httplib::Server& svr;
    std::thread thread;
    Guard(httplib::Server& s) : svr(s), thread([this] { svr.listen_after_bind(); }) {}
    ~Guard() {
      svr.stop();
      thread.join();
    }
  } guard(svr);
  std::string token;
  {
    auto start = httplib::Client("127.0.0.1", port)
                     .Post("/api/v1/pair/start");
    REQUIRE(start);
    std::string code = Json::parse(start->body).at("code");
    auto paired = httplib::Client("127.0.0.1", port)
                      .Post("/api/v1/pair/confirm",
                            Json{{"code", code}, {"deviceName", "pc"}}.dump(), kJson);
    REQUIRE(paired);
    token = Json::parse(paired->body).at("token");
  }
  httplib::Client cli("127.0.0.1", port);
  const std::string path = "/api/v1/tracks/" + trackId.get<std::string>() + "/stream";
  // 曲库列表能认出扩展名（L2 入队要用）。
  auto list = cli.Get("/api/v1/tracks?limit=5", bearer(token));
  REQUIRE(list);
  REQUIRE(list->status == 200);
  auto items = Json::parse(list->body)["items"];
  REQUIRE(items.size() == 1);
  CHECK(items[0]["format"] == "wav");
  // 没 token 401。
  auto anon = cli.Get(path);
  REQUIRE(anon);
  CHECK(anon->status == 401);
  // Range 续传：206，字节数对。
  auto ranged = cli.Get(path, {{"Authorization", "Bearer " + token}, {"Range", "bytes=10-19"}});
  REQUIRE(ranged);
  CHECK(ranged->status == 206);
  CHECK(ranged->body.size() == 10);
  // 整个文件和盘上一致。
  auto full = cli.Get(path, bearer(token));
  REQUIRE(full);
  CHECK(full->status == 200);
  const auto onDisk = yxtest::readAll(music.path / "01.wav");
  CHECK(full->body == onDisk);
}
