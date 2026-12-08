#include "handlers_download.h"

#include <stdexcept>
#include <string>

#include "download/download_manager.h"
#include "ffi/event_bus.h"
#include "handlers_common.h"
#include "util/paths.h"

namespace yinxia::core::ffi {
namespace {

using db::DownloadRecord;
using db::DownloadState;

Json toJson(const DownloadRecord& r) {
  return Json{
      {"id", r.id},
      {"sourceId", r.sourceId},
      {"remoteId", r.remoteId},
      {"title", r.title},
      {"artist", r.artist},
      {"album", r.album},
      {"url", r.url},
      {"format", r.format},
      {"quality", optToJson(r.quality)},
      // 服务器没给 Content-Length 时是 null，不是 0——UI 要据此显示成
      // 不确定进度条，而 0 会被算成 0%。
      {"bytesTotal", optToJson(r.bytesTotal)},
      {"bytesDone", r.bytesDone},
      {"state", std::string(db::toString(r.state))},
      {"errorCode", optToJson(r.errorCode)},
      {"license", optToJson(r.license)},
      {"pageUrl", optToJson(r.pageUrl)},
      {"coverUrl", optToJson(r.coverUrl)},
      {"filePath", optToJson(r.filePath)},
      {"createdAt", r.createdAt},
      {"updatedAt", r.updatedAt},
      // 迁移 004：'source' | 'l2'（从同步服务器拉的文件）。headers 不回——里面是 token。
      {"kind", r.kind},
  };
}

} // namespace

Json handleDownloadEnqueue(CoreContext& ctx, const Json& args) {
  db::DownloadRequest req;
  req.sourceId = requireString(args, "sourceId");
  req.remoteId = requireString(args, "remoteId");
  req.url = requireString(args, "url");
  req.format = requireString(args, "format");
  // format 要拼进落盘文件名当扩展名，`../x` 之类的就是路径穿越。
  if (!download::isSafeFormat(req.format)) {
    throw std::runtime_error("invalid_arg: format must be 1-10 ASCII letters/digits");
  }
  // 元数据是可选的：曲源能给多少给多少，给不出来就用落盘规则里的兜底
  // （"未知艺术家" / "未知专辑" / 用 remoteId 当文件名）。
  req.title = optString(args, "title").value_or(std::string());
  req.artist = optString(args, "artist").value_or(std::string());
  req.album = optString(args, "album").value_or(std::string());
  req.quality = optString(args, "quality");
  req.license = optString(args, "license");
  req.pageUrl = optString(args, "pageUrl");
  req.coverUrl = optString(args, "coverUrl");
  // 迁移 004：kind = source（缺省）| l2；headers 是字符串→字符串的对象（L2 带
  // Authorization）。l2 必须带 headers（没鉴权头服务器一律 401，不如这里就说）。
  if (auto kind = optString(args, "kind")) {
    if (*kind != db::kDownloadKindSource && *kind != db::kDownloadKindL2) {
      throw std::runtime_error("invalid_arg: kind must be source or l2");
    }
    req.kind = *kind;
  }
  if (args.is_object() && args.contains("headers") && !args["headers"].is_null()) {
    if (!args["headers"].is_object()) {
      throw std::runtime_error("invalid_arg: headers must be an object of strings");
    }
    Json headers = Json::object();
    for (auto it = args["headers"].begin(); it != args["headers"].end(); ++it) {
      if (!it.value().is_string()) {
        throw std::runtime_error("invalid_arg: headers must be an object of strings");
      }
      headers[it.key()] = it.value();
    }
    req.headers = headers.dump();
  }
  if (req.kind == db::kDownloadKindL2 && !req.headers) {
    throw std::runtime_error("invalid_arg: l2 downloads need headers (Authorization)");
  }
  if (args.is_object() && args.contains("bytesTotal") && !args["bytesTotal"].is_null()) {
    const auto total = intOr(args, "bytesTotal", 0);
    if (total < 0) throw std::runtime_error("invalid_arg: bytesTotal must be >= 0");
    req.bytesTotal = total;
  }
  return Json{{"id", ctx.downloads().enqueue(req)}};
}

Json handleDownloadPause(CoreContext& ctx, const Json& args) {
  // 和 library.scan.cancel 一样：按钮和任务自然结束之间天然有竞态，
  // 对一个已经结束的任务按暂停返回 {ok:false} 而不是报错。
  return Json{{"ok", ctx.downloads().pause(requireString(args, "id"))}};
}

Json handleDownloadResume(CoreContext& ctx, const Json& args) {
  return Json{{"ok", ctx.downloads().resume(requireString(args, "id"))}};
}

Json handleDownloadCancel(CoreContext& ctx, const Json& args) {
  return Json{{"ok", ctx.downloads().cancel(requireString(args, "id"))}};
}

Json handleDownloadRemove(CoreContext& ctx, const Json& args) {
  return Json{{"ok", ctx.downloads().remove(requireString(args, "id"))}};
}

Json handleDownloadRemoveAlbum(CoreContext& ctx, const Json& args) {
  // 键允许空串（空串 = 「未知艺术家/未知专辑」那一组），但**必须给**——
  // 少一个键和"匹配空分组"是两回事，前者是调用方写错了。requireString 把
  // 空串当缺失，用不得；optString 对缺失/null 返回 nullopt（类型不对自己
  // 会抛），把剩下的情况补成参数错误即可。
  std::string artist;
  if (auto v = optString(args, "artist")) {
    artist = *v;
  } else {
    throw std::runtime_error("invalid_arg: artist is required");
  }
  std::string album;
  if (auto v = optString(args, "album")) {
    album = *v;
  } else {
    throw std::runtime_error("invalid_arg: album is required");
  }

  const auto r = ctx.downloads().removeAlbum(artist, album);
  return Json{
      {"ok", true},
      {"removed", r.removed},
      {"filesDeleted", r.filesDeleted},
      {"bytesFreed", r.bytesFreed},
  };
}

Json handleDownloadList(CoreContext& ctx, const Json& args) {
  int64_t offset = 0;
  int64_t limit = 0;
  parsePaging(args, offset, limit);

  std::optional<DownloadState> state;
  if (auto s = optString(args, "state")) {
    try {
      state = db::parseDownloadState(*s);
    } catch (const std::invalid_argument&) {
      // 库里存了未知状态是数据损坏（repo_downloads 抛的那种），但**调用方**
      // 传了未知状态只是参数写错，要分开报。
      throw std::runtime_error("invalid_arg: unknown download state: " + *s);
    }
  }

  Json items = Json::array();
  for (const auto& row : ctx.downloads().list(state, offset, limit)) {
    items.push_back(toJson(row));
  }
  return Json{{"items", std::move(items)}};
}

Json handleDownloadConfigure(CoreContext& ctx, const Json& args) {
  download::Settings settings = ctx.downloads().settings();
  if (auto dir = optString(args, "dir")) settings.dir = util::pathFromUtf8(*dir);
  if (args.is_object() && args.contains("concurrency") && !args["concurrency"].is_null()) {
    // 超出 1–6 由 configure 自己夹断（§6.5）。这里不报错：设置页滑块的范围
    // 变了、或者旧配置文件里存着别的值时，把它纠正成合法值比让启动失败好。
    settings.concurrency = static_cast<int>(intOr(args, "concurrency", settings.concurrency));
  }
  if (args.is_object() && args.contains("maxBytesPerSecond") &&
      !args["maxBytesPerSecond"].is_null()) {
    const auto bps = intOr(args, "maxBytesPerSecond", 0);
    if (bps < 0) throw std::runtime_error("invalid_arg: maxBytesPerSecond must be >= 0");
    settings.maxBytesPerSecond = bps;
  }
  if (auto ua = optString(args, "userAgent")) settings.userAgent = *ua;

  ctx.downloads().configure(settings);
  // 下载目录已经在盘上、却不在任何音乐目录之下时，把它登记成库根（FR-3.1
  // 「下载完成即入库」，design.md §18.8 落地注）。要赶在 start() 之前：随后
  // App 的启动扫描拿到的库根清单里就有它，以前下过、却一直没入过库的歌这一次
  // 就补进来。目录还没建出来（新装机）时什么都不做，等第一首歌下完再说。
  bool downloadRootAdded = false;
  ctx.downloads().ensureLibraryRoot(&downloadRootAdded);
  // 设置应用完了才放队列——上次退出时还排着队的任务到这一刻才知道该往哪儿
  // 落盘（见 DownloadManager::start 的注释）。
  ctx.downloads().start();

  if (downloadRootAdded) ctx.events().emit("library.changed", "", Json{{"scope", "roots"}});

  const auto applied = ctx.downloads().settings();
  return Json{
      {"dir", util::pathToUtf8(applied.dir)},
      {"concurrency", applied.concurrency},
      {"maxBytesPerSecond", applied.maxBytesPerSecond},
      {"userAgent", applied.userAgent},
      // 没 vendor libcurl 的构建（§16.6）在这里暴露出来，设置页可以据此把
      // 在线曲源整块灰掉，而不是等用户点了下载才告诉他不支持。
      {"httpAvailable", download::hasHttpSupport()},
  };
}

} // namespace yinxia::core::ffi
