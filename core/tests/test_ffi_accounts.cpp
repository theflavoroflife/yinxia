// design.md §19.3 / §19.5.3：三种存储账号的 account.upsert 校验和远程根的路径
// 规则（WebDAV 的在 test_ffi_scan.cpp 里随扫描一起测，这里管 Google Drive 和
// 百度网盘）。
#include <catch2/catch_test_macros.hpp>

#include <string>

#include "ffi_test_util.h"

using nlohmann::json;
using yxtest::Ctx;
using yxtest::TempDir;
using yxtest::data;
using yxtest::errorCode;
using yxtest::openCtx;

namespace {

json upsert(const char* kind, const std::string& identity, const json& config,
            const std::string& displayName = "Cloud") {
  return json{{"kind", kind}, {"identity", identity}, {"displayName", displayName},
              {"config", config}};
}

} // namespace

TEST_CASE("baidu accounts keep only the app name and roots are relative to the app folder", "[ffi][accounts]") {
  TempDir dir;
  Ctx ctx;
  openCtx(ctx, dir);

  // 身份必须是 uk（纯数字）；config 只留应用名，别的键（哪怕是令牌）一概不存。
  CHECK(errorCode(ctx.ptr, "account.upsert",
                  upsert("baidu", "not-a-uk", {{"appName", "yinxia"}}).dump()) == "invalid_arg");
  CHECK(errorCode(ctx.ptr, "account.upsert",
                  upsert("baidu", "123456", {{"appName", "a/b"}}).dump()) == "invalid_arg");
  CHECK(errorCode(ctx.ptr, "account.upsert",
                  upsert("baidu", "123456", json::object()).dump()) == "invalid_arg");
  const auto account = data(ctx.ptr, "account.upsert",
                            upsert("baidu", "123456",
                                   {{"appName", "yinxia"}, {"accessToken", "exclude-me"}})
                                .dump())["id"].get<std::string>();
  const auto listed = data(ctx.ptr, "account.list").dump();
  CHECK(listed.find("exclude-me") == std::string::npos);
  const auto saved = data(ctx.ptr, "account.list")["accounts"][0];
  CHECK(saved["config"] == json{{"appName", "yinxia"}, {"useProxy", false}});
  CHECK(saved["identity"] == "123456");

  // 根路径 = baidu://<uk>/<应用目录下的相对路径>（和 WebDAV 一样分段后百分号
  // 编码）；locator 是没编码的那段相对路径。
  const std::string music = "Music/\xE5\x8D\x8E\xE8\xAF\xAD";
  const std::string encoded = "baidu://123456/Music/%E5%8D%8E%E8%AF%AD";
  const auto root = data(ctx.ptr, "library.addRoot",
                         json{{"kind", "baidu"}, {"accountId", account},
                              {"path", encoded},
                              {"locator", music},
                              {"displayName", "\xE5\x8D\x8E\xE8\xAF\xAD"}}
                             .dump())["rootId"];
  const auto row = data(ctx.ptr, "library.roots")["items"][0];
  CHECK(row["id"] == root);
  CHECK(row["kind"] == "baidu");
  CHECK(row["priority"] == 40);
  CHECK(row["locator"] == music);
  CHECK(row["path"] == encoded);

  // 账号根（应用目录本身）：locator 为空，路径没有尾斜杠。
  CHECK_NOTHROW(data(ctx.ptr, "library.addRoot",
                     json{{"kind", "baidu"}, {"accountId", account},
                          {"path", "baidu://123456"}, {"locator", ""}}
                         .dump()));

  // 路径和 locator 对不上、或是别的账号（uk 不同）的路径：拒绝。
  CHECK(errorCode(ctx.ptr, "library.addRoot",
                  json{{"kind", "baidu"}, {"accountId", account},
                       {"path", "baidu://123456/Other"}, {"locator", "Music"}}
                      .dump()) == "invalid_arg");
  CHECK(errorCode(ctx.ptr, "library.addRoot",
                  json{{"kind", "baidu"}, {"accountId", account},
                       {"path", "baidu://999/Music"}, {"locator", "Music"}}
                      .dump()) == "invalid_arg");
  CHECK(errorCode(ctx.ptr, "library.addRoot",
                  json{{"kind", "baidu"}, {"accountId", account},
                       {"path", "baidu://123456/../x"}, {"locator", "../x"}}
                      .dump()) == "invalid_arg");

  // 同一路径再添加返回同一个根；移除账号后根变成待授权，绑回同 uk 的账号即可恢复。
  const auto again = data(ctx.ptr, "library.addRoot",
                          json{{"kind", "baidu"}, {"accountId", account},
                               {"path", encoded}, {"locator", music}}
                              .dump())["rootId"];
  CHECK(again == root);
  data(ctx.ptr, "account.remove", json{{"id", account}}.dump());
  CHECK(data(ctx.ptr, "library.roots")["items"][0]["state"] == "needs_auth");
  const auto other = data(ctx.ptr, "account.upsert",
                          upsert("baidu", "123456", {{"appName", "yinxia"}}).dump())["id"];
  CHECK_NOTHROW(data(ctx.ptr, "library.updateRoot",
                     json{{"id", root}, {"accountId", other}}.dump()));
  CHECK(data(ctx.ptr, "library.roots")["items"][0]["state"] == "ready");

  // 身份不能改：同一行 upsert 时换了 uk 会被拒。
  auto renamed = upsert("baidu", "654321", {{"appName", "yinxia"}});
  renamed["id"] = other;
  CHECK(errorCode(ctx.ptr, "account.upsert", renamed.dump()) == "invalid_arg");
}

TEST_CASE("google drive accounts reject identities without an email and roots without a folder id", "[ffi][accounts]") {
  TempDir dir;
  Ctx ctx;
  openCtx(ctx, dir);
  CHECK(errorCode(ctx.ptr, "account.upsert",
                  upsert("gdrive", "not-an-email", json::object()).dump()) == "invalid_arg");
  const auto account = data(ctx.ptr, "account.upsert",
                            upsert("gdrive", "someone@example.com",
                                   {{"accessToken", "exclude-me"}})
                                .dump())["id"].get<std::string>();
  CHECK(data(ctx.ptr, "account.list").dump().find("exclude-me") == std::string::npos);
  CHECK(errorCode(ctx.ptr, "library.addRoot",
                  json{{"kind", "gdrive"}, {"accountId", account},
                       {"path", "gdrive://folder/not a real id"}, {"locator", "not a real id"}}
                      .dump()) == "invalid_arg");
  const auto root = data(ctx.ptr, "library.addRoot",
                         json{{"kind", "gdrive"}, {"accountId", account},
                              {"path", "gdrive://folder/abc-_123"}, {"locator", "abc-_123"}}
                             .dump())["rootId"];
  CHECK(data(ctx.ptr, "library.roots")["items"][0]["priority"] == 30);
  CHECK(root == data(ctx.ptr, "library.roots")["items"][0]["id"].get<std::string>());
}

TEST_CASE("accounts keep the per-account proxy switch and default to on only for google drive", "[ffi][accounts]") {
  TempDir dir;
  Ctx ctx;
  openCtx(ctx, dir);
  const auto id = [](const json& result) { return result["id"].get<std::string>(); };
  // 账号列表按创建时刻排，同一毫秒里建的几个先后不一定：按 id 找。
  const auto configOf = [&](const std::string& accountId) {
    // 列表先落在局部变量上：直接拿 data(...)["accounts"] 当 range，临时对象
    // 在第一轮循环之前就析构了。
    const auto accounts = data(ctx.ptr, "account.list")["accounts"];
    for (const auto& row : accounts) {
      if (row["id"] == accountId) return row["config"];
    }
    return json();
  };

  // design.md §19.2 #23：走不走代理记在账号 config 的 useProxy 里。Google Drive
  // 缺省走，百度网盘和 WebDAV 缺省不走；没带这个键的 upsert 按缺省补上。
  const auto drive = id(data(ctx.ptr, "account.upsert",
                             upsert("gdrive", "someone@example.com", json::object())
                                 .dump()));
  const auto baidu = id(data(ctx.ptr, "account.upsert",
                             upsert("baidu", "123456", {{"appName", "yinxia"}}).dump()));
  const auto dav = id(data(ctx.ptr, "account.upsert",
                           upsert("webdav", "https://dav.example.com/|alice",
                                  {{"baseUrl", "https://dav.example.com/"}})
                               .dump()));
  CHECK(configOf(drive) == json{{"useProxy", true}});
  CHECK(configOf(baidu) == json{{"appName", "yinxia"}, {"useProxy", false}});
  CHECK(configOf(dav) == json{{"baseUrl", "https://dav.example.com/"},
                              {"allowCleartext", false},
                              {"useProxy", false}});
  CHECK(data(ctx.ptr, "account.list")["accounts"].size() == 3);

  // 整行覆盖：重新 upsert 时带上 useProxy=false 才关得上；再 upsert 一次不带
  // 这个键，就回到缺省（所以客户端换别的字段时必须把它原样再发一遍）。
  CHECK(id(data(ctx.ptr, "account.upsert",
                upsert("gdrive", "someone@example.com", {{"useProxy", false}}).dump())) ==
        drive);
  CHECK(configOf(drive) == json{{"useProxy", false}});
  data(ctx.ptr, "account.upsert",
       upsert("gdrive", "someone@example.com", json::object()).dump());
  CHECK(configOf(drive) == json{{"useProxy", true}});

  // 不是布尔值：拒绝。令牌之类的别的键照旧不存。
  CHECK(errorCode(ctx.ptr, "account.upsert",
                  upsert("baidu", "999", {{"appName", "yinxia"}, {"useProxy", "yes"}})
                      .dump()) == "invalid_arg");
  const auto proxied = id(data(ctx.ptr, "account.upsert",
                               upsert("baidu", "999",
                                      {{"appName", "yinxia"},
                                       {"useProxy", true},
                                       {"accessToken", "exclude-me"}})
                                   .dump()));
  CHECK(proxied != baidu);
  CHECK(configOf(proxied) == json{{"appName", "yinxia"}, {"useProxy", true}});
  CHECK(data(ctx.ptr, "account.list").dump().find("exclude-me") == std::string::npos);
}
