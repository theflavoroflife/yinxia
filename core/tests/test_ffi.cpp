// M1 验收标准（docs/design.md §13.3）：
// 经 C ABI 走通 yx_init -> yx_call("app.info") -> yx_shutdown 全链路。
#include "ffi_test_util.h"

#include <fstream>
#include <sstream>

#include "ffi/crash_record.h"
#include "util/json.h"
#include "util/log.h"
#include "util/paths.h"

using namespace yxtest;

namespace {

std::string slurp(const std::filesystem::path& p) {
  std::ifstream in(p, std::ios::binary);
  std::ostringstream buf;
  buf << in.rdbuf();
  return buf.str();
}

} // namespace

TEST_CASE("yx_abi_version matches the header constant", "[ffi]") {
  REQUIRE(yx_abi_version() == YX_ABI_VERSION);
}

TEST_CASE("app.info round-trips through the C ABI", "[ffi]") {
  TempDir dir;
  Ctx ctx;
  openCtx(ctx, dir);

  auto info = data(ctx.ptr, "app.info");
  CHECK(info["name"] == "yinxia");
  CHECK(info["abiVersion"] == YX_ABI_VERSION);
  CHECK(info["dataDir"] == dir.path.string());
}

TEST_CASE("yx_init creates the database file under dataDir", "[ffi]") {
  TempDir dir;
  Ctx ctx;
  openCtx(ctx, dir);

  auto dbPath = data(ctx.ptr, "app.info")["dbPath"].get<std::string>();
  CHECK(dbPath == dir.dbPath());
  CHECK(std::filesystem::exists(dbPath)); // 目录和库文件都是 yx_init 现场建的
}

TEST_CASE("yx_init accepts an explicit in-memory dbPath", "[ffi]") {
  Ctx ctx;
  char* err = nullptr;
  ctx.ptr = yx_init(R"({"dataDir":"","dbPath":":memory:"})", nullptr, nullptr, &err);
  REQUIRE(err == nullptr);
  REQUIRE(ctx.ptr != nullptr);
  CHECK(data(ctx.ptr, "app.info")["dbPath"] == ":memory:");
}

TEST_CASE("yx_init without dataDir or dbPath reports invalid_arg", "[ffi]") {
  char* err = nullptr;
  yx_ctx* ctx = yx_init("{}", nullptr, nullptr, &err);
  REQUIRE(ctx == nullptr);
  REQUIRE(err != nullptr);
  CHECK(std::string(err).find("invalid_arg") == 0);
  yx_string_free(err);
}

TEST_CASE("unknown methods come back as an error envelope", "[ffi]") {
  TempDir dir;
  Ctx ctx;
  openCtx(ctx, dir);
  CHECK(errorCode(ctx.ptr, "no.such.method", "{}") == "method_not_found");
}

TEST_CASE("malformed paths_json fails init and reports an error", "[ffi]") {
  char* err = nullptr;
  yx_ctx* ctx = yx_init("{not json", nullptr, nullptr, &err);
  REQUIRE(ctx == nullptr);
  REQUIRE(err != nullptr);
  yx_string_free(err);
}

TEST_CASE("bad call input comes back as invalid_arg, not a crash", "[ffi]") {
  // 参数是调用方给的，坏 JSON / 坏 UTF-8 / 空指针都是"参数不对"，不是
  // internal——更不能一路抛出 C ABI 把宿主带走。
  TempDir dir;
  Ctx ctx;
  openCtx(ctx, dir);
  CHECK(errorCode(ctx.ptr, "app.info", "{not json") == "invalid_arg");
  CHECK(errorCode(ctx.ptr, "playlist.create", "{\"name\":\"\xff\xfe\"}") == "invalid_arg");

  char* raw = yx_call(ctx.ptr, nullptr, "{}");
  REQUIRE(raw != nullptr);
  CHECK(nlohmann::json::parse(raw)["error"]["code"] == "invalid_arg");
  yx_string_free(raw);
  raw = yx_call(nullptr, "app.info", "{}");
  REQUIRE(raw != nullptr);
  CHECK(nlohmann::json::parse(raw)["error"]["code"] == "invalid_arg");
  yx_string_free(raw);
}

TEST_CASE("dumpJson survives strings that are not UTF-8", "[ffi][json]") {
  // 中文 Windows 上 std::error_code::message() 是 GBK。原样 dump() 会抛
  // type_error 316——在 yx_call 的 catch 里再抛一次就直接出了 C ABI。
  const nlohmann::json j = {{"message", std::string("\xb4\xed\xce\xf3")}};
  std::string out;
  REQUIRE_NOTHROW(out = yinxia::dumpJson(j));
  CHECK(nlohmann::json::parse(out)["message"].is_string());
}

TEST_CASE("the device id is generated once and reused on reopen", "[ffi]") {
  TempDir dir;
  std::string first;
  {
    Ctx ctx;
    openCtx(ctx, dir);
    // 通过一次写操作把 device_id 带出来：它不在 app.info 里（那是给前端看的
    // 信息，设备标识属于同步层的内部细节）。
    auto id = data(ctx.ptr, "playlist.create", R"({"name":"P"})")["id"].get<std::string>();
    (void)id;
    first = data(ctx.ptr, "playlist.list")["items"][0]["deviceId"].get<std::string>();
    CHECK(first.size() == 36); // UUIDv7
  }
  Ctx reopened;
  openCtx(reopened, dir);
  data(reopened.ptr, "playlist.create", R"({"name":"Q"})");
  auto items = data(reopened.ptr, "playlist.list")["items"];
  REQUIRE(items.size() == 2);
  CHECK(items[1]["deviceId"] == first); // 重开同一个库拿到同一个 device_id
}

TEST_CASE("yx_init writes a log file when paths_json asks for one", "[ffi][log]") {
  // §8.1 的 `<dataDir>/logs`。日志是**按需装**的，所以这里显式给 logDir——
  // 别的几百个用例都不给，于是测试进程里既不产生日志文件，也不会在临时目录里
  // 留下打不开的文件句柄（§14.8）。
  TempDir dir;
  const auto logs = dir.path / "logs";
  {
    Ctx ctx;
    char* err = nullptr;
    const auto args = nlohmann::json{{"dataDir", dir.path.string()},
                                     {"dbPath", dir.dbPath()},
                                     {"logDir", logs.string()},
                                     {"logLevel", "debug"}}
                          .dump();
    ctx.ptr = yx_init(args.c_str(), nullptr, nullptr, &err);
    REQUIRE(err == nullptr);
    REQUIRE(ctx.ptr != nullptr);

    CHECK(yinxia::util::logLevel() == yinxia::util::LogLevel::Debug);
    CHECK(yinxia::util::logFilePath() == logs / "yinxia.log");

    // 失败的调用要留痕——这是日志最主要的用途（§4.4）。成功的不记。
    CHECK(errorCode(ctx.ptr, "no.such.method", "{}") == "method_not_found");
    data(ctx.ptr, "app.info");

    const auto text = slurp(logs / "yinxia.log");
    CHECK(text.find("core: 已启动") != std::string::npos);
    CHECK(text.find("no.such.method") != std::string::npos);
    CHECK(text.find("method_not_found") != std::string::npos);
    CHECK(text.find("app.info") == std::string::npos);
  }
  // yx_shutdown 必须把文件句柄还回去，否则 Windows 上这个临时目录删不掉。
  CHECK(yinxia::util::logFilePath().empty());
  CHECK(std::filesystem::remove_all(logs) > 0);
}

TEST_CASE("yx_init writes no log at all without logDir", "[ffi][log]") {
  TempDir dir;
  Ctx ctx;
  openCtx(ctx, dir);
  CHECK(errorCode(ctx.ptr, "no.such.method", "{}") == "method_not_found");
  CHECK(yinxia::util::logFilePath().empty());
  CHECK_FALSE(std::filesystem::exists(dir.path / "logs"));
}

// §7.4「崩溃」的核心一半：catch(...) 兜底往 <dataDir>\crash\ 写 core-*.txt。
// 兜底路径本身是重点——它不能再炸、要封顶、格式要和 Dart 侧的
// flutter-*.txt 对得上（previousCrashes 认两种前缀）。
TEST_CASE("writeCrashRecord", "[ffi][crash]") {
  TempDir dir;

  SECTION("落盘：目录现建，命名 core-*.txt，内容三要素") {
    yinxia::core::ffi::writeCrashRecord(dir.path.string(),
                                        "library.tracks.query", "boom");
    std::error_code ec;
    const auto entries =
        yinxia::util::listDirectory(dir.path / "crash", ec);
    REQUIRE_FALSE(ec);
    REQUIRE(entries.size() == 1);
    const auto name = entries[0].name.string();
    CHECK(name.starts_with("core-"));
    CHECK(name.ends_with(".txt"));
    const auto text = slurp(dir.path / "crash" / name);
    CHECK(text.find("kind: core-uncaught") != std::string::npos);
    CHECK(text.find("method: library.tracks.query") != std::string::npos);
    CHECK(text.find("error: boom") != std::string::npos);
    CHECK(text.find("time: ") != std::string::npos);
  }

  SECTION("留 10 份封顶：超了不写（只停不删）") {
    for (int i = 0; i < 12; i++) {
      yinxia::core::ffi::writeCrashRecord(dir.path.string(), "m", "x");
    }
    std::error_code ec;
    const auto entries =
        yinxia::util::listDirectory(dir.path / "crash", ec);
    REQUIRE_FALSE(ec);
    CHECK(entries.size() == 10);
  }

  SECTION("dataDir 为空 / 建不了目录：静默不抛") {
    yinxia::core::ffi::writeCrashRecord("", "m", "x");
    // crash 目录的位置上压一个文件：createDirs 失败，兜底得吞掉。
    std::ofstream(dir.path / "blocked", std::ios::binary) << 'x';
    yinxia::core::ffi::writeCrashRecord((dir.path / "blocked").string(),
                                        "m", "x");
  }
}
