#include "dispatch.h"

#include <functional>
#include <stdexcept>
#include <unordered_map>

#include "yx/ffi.h"

namespace yinxia::core::ffi {

namespace {

// M1 验收标准（design.md §13.3）：app.info 返回正确信息。
// 后续每新增一个方法，按 design.md §4.2 的方法表（library.*、playlist.*、
// favorite.*、history.*、playstate.*、download.*、transcode.*、sync.*）
// 逐条加进 methodTable()，具体实现落在对应子模块（§14.2–§14.9），
// dispatch.cpp 本身只做"名字 -> handler"的转发，不写业务逻辑。
Json handleAppInfo(CoreContext& ctx, const Json& /*args*/) {
  return Json{
      {"name", "yinxia"},
      {"abiVersion", YX_ABI_VERSION},
      {"dataDir", ctx.paths.dataDir},
  };
}

using Handler = std::function<Json(CoreContext&, const Json&)>;

const std::unordered_map<std::string, Handler>& methodTable() {
  static const std::unordered_map<std::string, Handler> table = {
      {"app.info", handleAppInfo},
  };
  return table;
}

} // namespace

Json dispatch(CoreContext& ctx, std::string_view method, const Json& args) {
  const auto& table = methodTable();
  auto it = table.find(std::string(method));
  if (it == table.end()) {
    // 前缀 "method_not_found:" 供 ffi_api.cpp 的 extractErrorCode 解析成
    // error.code；真正的错误码枚举随各模块落地在本文件和 design.md §4.4
    // 的错误码表之间保持同步。
    throw std::runtime_error("method_not_found: " + std::string(method));
  }
  return it->second(ctx, args);
}

} // namespace yinxia::core::ffi
