// M1 验收标准（docs/design.md §13.3）：
// 经 C ABI 走通 yx_init -> yx_call("app.info") -> yx_shutdown 全链路。
#include <catch2/catch_test_macros.hpp>

#include <nlohmann/json.hpp>

#include "yx/ffi.h"

using nlohmann::json;

namespace {

// 包一层 RAII，避免某条 REQUIRE 失败时漏掉 yx_shutdown。
struct Ctx {
  yx_ctx* ptr = nullptr;
  ~Ctx() {
    if (ptr) yx_shutdown(ptr);
  }
};

json call(yx_ctx* ctx, const char* method, const char* args) {
  char* raw = yx_call(ctx, method, args);
  REQUIRE(raw != nullptr);
  json parsed = json::parse(raw);
  yx_string_free(raw);
  return parsed;
}

} // namespace

TEST_CASE("yx_abi_version matches the header constant", "[ffi]") {
  REQUIRE(yx_abi_version() == YX_ABI_VERSION);
}

TEST_CASE("app.info round-trips through the C ABI", "[ffi]") {
  Ctx ctx;
  char* err = nullptr;
  ctx.ptr = yx_init(R"({"dataDir":"/tmp/yinxia-test"})", nullptr, nullptr, &err);
  REQUIRE(err == nullptr);
  REQUIRE(ctx.ptr != nullptr);

  auto result = call(ctx.ptr, "app.info", "{}");
  REQUIRE(result["ok"] == true);
  REQUIRE(result["data"]["name"] == "yinxia");
  REQUIRE(result["data"]["abiVersion"] == YX_ABI_VERSION);
  REQUIRE(result["data"]["dataDir"] == "/tmp/yinxia-test");
}

TEST_CASE("unknown methods come back as an error envelope", "[ffi]") {
  Ctx ctx;
  char* err = nullptr;
  ctx.ptr = yx_init(R"({"dataDir":"/tmp/yinxia-test"})", nullptr, nullptr, &err);
  REQUIRE(ctx.ptr != nullptr);

  auto result = call(ctx.ptr, "no.such.method", "{}");
  REQUIRE(result["ok"] == false);
  REQUIRE(result["error"]["code"] == "method_not_found");
}

TEST_CASE("malformed paths_json fails init and reports an error", "[ffi]") {
  char* err = nullptr;
  yx_ctx* ctx = yx_init("{not json", nullptr, nullptr, &err);
  REQUIRE(ctx == nullptr);
  REQUIRE(err != nullptr);
  yx_string_free(err);
}
