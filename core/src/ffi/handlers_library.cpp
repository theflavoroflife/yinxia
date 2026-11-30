#include "handlers_library.h"

#include <algorithm>
#include <stdexcept>
#include <string>
#include <vector>

#include "cover/cover_cache.h"
#include "db/repo_library.h"
#include "db/repo_roots.h"
#include "db/repo_tracks.h"
#include "handlers_common.h"
#include "meta/lyrics.h"
#include "scan/scanner.h"
#include "scan/walker.h"

namespace yinxia::core::ffi {
namespace {

db::TrackSortField parseSortField(const std::string& field) {
  if (field == "addedAt") return db::TrackSortField::kAddedAt;
  if (field == "title") return db::TrackSortField::kTitle;
  if (field == "artist") return db::TrackSortField::kArtist;
  if (field == "album") return db::TrackSortField::kAlbum;
  if (field == "durationMs") return db::TrackSortField::kDurationMs;
  throw std::runtime_error("invalid_arg: unknown sort field: " + field);
}

// albums/artists 的参数只有一个 {filter:{search}}，比 tracks.query 简单得多，
// 单独抽一个小解析器，免得为了复用把 tracks 那套 filter 解析撑成通用框架。
std::optional<std::string> parseSearchFilter(const Json& args) {
  if (!args.is_object()) return std::nullopt;
  auto it = args.find("filter");
  if (it == args.end() || it->is_null()) return std::nullopt;
  if (!it->is_object()) {
    throw std::runtime_error("invalid_arg: filter must be an object");
  }
  return optString(*it, "search");
}

// optional<string> -> optional<string_view>，指向的还是入参里的那个 string，
// 所以调用点必须保证原值活到查询结束（这里都是同一个表达式内，没问题）。
std::optional<std::string_view> toView(const std::optional<std::string>& s) {
  if (!s) return std::nullopt;
  return std::string_view(*s);
}

Json folderToJson(const db::FolderNode& node) {
  Json children = Json::array();
  for (const auto& c : node.children) children.push_back(folderToJson(c));
  return Json{
      {"name", node.name},
      {"path", node.path},
      {"trackCount", node.trackCount}, // 只含直接挂在这一层的曲目，不含子目录
      {"children", std::move(children)},
  };
}

// std::optional<T> -> JSON：空值落成 null，而不是省略这个键。前端拿到的
// Track 形状因此是固定的，不用对每个可选字段都写 containsKey 判断。
Json trackToJson(const db::TrackRecord& t) {
  return Json{
      {"id", t.id},
      {"rootId", t.rootId},
      {"path", t.path},
      {"contentId", optToJson(t.contentId)},
      {"title", t.title},
      {"artist", t.artist},
      {"album", t.album},
      {"albumArtist", t.albumArtist},
      {"trackNo", optToJson(t.trackNo)},
      {"discNo", optToJson(t.discNo)},
      {"year", optToJson(t.year)},
      {"genre", optToJson(t.genre)},
      {"durationMs", t.durationMs},
      {"bitrate", optToJson(t.bitrate)},
      {"sampleRate", optToJson(t.sampleRate)},
      {"channels", optToJson(t.channels)},
      {"format", optToJson(t.format)},
      {"size", t.size},
      {"mtime", t.mtime},
      {"coverId", optToJson(t.coverId)},
      {"sourceId", optToJson(t.sourceId)},
      {"remoteId", optToJson(t.remoteId)},
      {"addedAt", t.addedAt},
      {"rev", t.rev},
      {"updatedAt", t.updatedAt},
      {"deletedAt", optToJson(t.deletedAt)},
  };
}

} // namespace

Json handleTracksGet(CoreContext& ctx, const Json& args) {
  auto id = requireString(args, "id");

  auto track = db::getById(ctx.db(), id);
  if (!track) {
    throw std::runtime_error("not_found: track " + id);
  }
  return Json{{"track", trackToJson(*track)}};
}

Json handleTracksQuery(CoreContext& ctx, const Json& args) {
  db::TrackFilter filter;
  if (args.is_object()) {
    auto it = args.find("filter");
    if (it != args.end() && !it->is_null()) {
      if (!it->is_object()) {
        throw std::runtime_error("invalid_arg: filter must be an object");
      }
      filter.rootId = optString(*it, "rootId");
      filter.search = optString(*it, "search");
      // 详情页的精确键（§7.2）：专辑 (albumArtist, album)、艺术家 artist。
      // 空串是合法值（未知专辑/未知艺术家），靠「键在场」而非「非空」区分。
      filter.albumArtist = optString(*it, "albumArtist");
      filter.album = optString(*it, "album");
      filter.artist = optString(*it, "artist");
    }
  }

  db::TrackSort sort;
  if (args.is_object()) {
    auto it = args.find("sort");
    if (it != args.end() && !it->is_null()) {
      if (!it->is_object()) {
        throw std::runtime_error("invalid_arg: sort must be an object");
      }
      if (auto field = optString(*it, "field")) {
        sort.field = parseSortField(*field);
      }
      auto descIt = it->find("desc");
      if (descIt != it->end() && !descIt->is_null()) {
        if (!descIt->is_boolean()) {
          throw std::runtime_error("invalid_arg: sort.desc must be a boolean");
        }
        sort.descending = descIt->get<bool>();
      }
    }
  }

  int64_t offset = 0;
  int64_t limit = 0;
  parsePaging(args, offset, limit);

  auto page = db::queryPage(ctx.db(), filter, sort, offset, limit);
  Json items = Json::array();
  for (const auto& t : page.items) items.push_back(trackToJson(t));
  return Json{{"total", page.total}, {"items", std::move(items)}};
}

Json handleAddRoot(CoreContext& ctx, const Json& args) {
  auto path = requireString(args, "path");
  auto& db = ctx.db();

  auto txn = db.begin();
  auto id = db::addRoot(db, path, CoreContext::nowMs());
  txn.commit();
  // 这里只登记路径，不触发扫描——扫描是 library.scan.start 的事（§4.2），
  // 两件事分开，用户才能先把几个目录都加上再统一扫一次。
  return Json{{"rootId", id}};
}

Json handleRemoveRoot(CoreContext& ctx, const Json& args) {
  auto rootId = requireString(args, "rootId");
  bool deleteTracks = boolOr(args, "deleteTracks", false);
  auto& db = ctx.db();

  auto txn = db.begin();
  if (!db::getRootById(db, rootId)) {
    throw std::runtime_error("not_found: root " + rootId);
  }
  db::removeRoot(db, rootId, deleteTracks, CoreContext::nowMs(), ctx.deviceId());
  txn.commit();
  return Json{{"ok", true}};
}

Json handleRoots(CoreContext& ctx, const Json& /*args*/) {
  Json items = Json::array();
  for (const auto& r : db::listRoots(ctx.db())) {
    items.push_back(Json{
        {"id", r.id},
        {"path", r.path},
        {"enabled", r.enabled},
        {"addedAt", r.addedAt},
        {"count", r.trackCount}, // §4.2 里这个字段就叫 count
    });
  }
  return Json{{"items", std::move(items)}};
}

Json handleStats(CoreContext& ctx, const Json& args) {
  auto rootId = optString(args, "rootId"); // 缺省 = 统计整个库
  auto stats = rootId ? db::queryStats(ctx.db(), std::string_view(*rootId))
                      : db::queryStats(ctx.db());
  return Json{
      {"tracks", stats.tracks},
      {"albums", stats.albums},
      {"artists", stats.artists},
      {"durationMs", stats.durationMs},
      {"sizeBytes", stats.sizeBytes},
  };
}

Json handleAlbumsQuery(CoreContext& ctx, const Json& args) {
  auto search = parseSearchFilter(args);
  int64_t offset = 0;
  int64_t limit = 0;
  parsePaging(args, offset, limit);

  auto page = db::queryAlbums(ctx.db(), toView(search), offset, limit);
  Json items = Json::array();
  for (const auto& a : page.items) {
    items.push_back(Json{
        {"album", a.album},
        {"albumArtist", a.albumArtist},
        {"trackCount", a.trackCount},
        {"durationMs", a.durationMs},
        {"year", optToJson(a.year)},
        {"coverId", optToJson(a.coverId)},
    });
  }
  return Json{{"total", page.total}, {"items", std::move(items)}};
}

Json handleArtistsQuery(CoreContext& ctx, const Json& args) {
  auto search = parseSearchFilter(args);
  int64_t offset = 0;
  int64_t limit = 0;
  parsePaging(args, offset, limit);

  auto page = db::queryArtists(ctx.db(), toView(search), offset, limit);
  Json items = Json::array();
  for (const auto& a : page.items) {
    items.push_back(Json{
        {"artist", a.artist},
        {"trackCount", a.trackCount},
        {"albumCount", a.albumCount},
        {"durationMs", a.durationMs},
    });
  }
  return Json{{"total", page.total}, {"items", std::move(items)}};
}

Json handleFoldersQuery(CoreContext& ctx, const Json& args) {
  auto rootId = requireString(args, "rootId");
  auto& db = ctx.db();
  if (!db::getRootById(db, rootId)) {
    throw std::runtime_error("not_found: root " + rootId);
  }
  return Json{{"tree", folderToJson(db::queryFolders(db, rootId))}};
}

Json handleScanStart(CoreContext& ctx, const Json& args) {
  std::vector<std::string> rootIds;
  if (args.is_object()) {
    auto it = args.find("rootIds");
    if (it != args.end() && !it->is_null()) {
      rootIds = requireStringArray(args, "rootIds");
    }
  }
  // Scanner::start 在当前线程（dispatch 已持有 dbMutex）里做完参数校验和
  // root 解析，再把真正的扫描甩给后台线程，所以这个调用是立即返回的。
  return Json{{"scanId", ctx.scanner().start(rootIds)}};
}

Json handleScanCancel(CoreContext& ctx, const Json& args) {
  auto scanId = optString(args, "scanId").value_or(std::string());
  return Json{{"ok", ctx.scanner().cancel(scanId)}};
}

Json handleScanStatus(CoreContext& ctx, const Json& args) {
  (void)args;
  auto s = ctx.scanner().status();
  return Json{
      {"running", s.state == scan::ScanState::kRunning},
      {"state", scan::scanStateName(s.state)},
      {"scanId", s.scanId},
      {"total", s.total},
      {"scanned", s.scanned},
      {"currentFile", s.currentFile},
      {"added", s.added},
      {"updated", s.updated},
      {"removed", s.removed},
      {"skipped", s.unchanged},
      {"skippedEncrypted", s.skippedEncrypted},
      {"needsMeta", s.needsMeta},
      {"startedAt", s.startedAt},
      {"finishedAt", s.finishedAt},
      {"error", s.error},
  };
}

Json handleCoverGet(CoreContext& ctx, const Json& args) {
  // 取封面的键二选一：trackId（走完整的 §6.2 优先级链，含同专辑借封面）
  // 或 coverId（专辑/曲目聚合里带出来的 sha1，直接按 id 取）。专辑网格
  // 用后者：`library.albums.query` 的 coverId 本来就是组内 MAX(cover_id)
  // ——借封面在聚合时已经发生过了，再借一次没有意义；文件不在缓存里
  // 就老老实实 null，让 UI 显示占位图。
  const auto trackId = optString(args, "trackId");
  const auto coverIdArg = optString(args, "coverId");
  if (trackId && trackId->empty()) {
    throw std::runtime_error("invalid_arg: trackId is required");
  }
  if (trackId && coverIdArg) {
    throw std::runtime_error("invalid_arg: trackId and coverId are mutually exclusive");
  }
  if (coverIdArg && coverIdArg->empty()) {
    throw std::runtime_error("invalid_arg: coverId is required");
  }
  if (!trackId && !coverIdArg) {
    throw std::runtime_error("invalid_arg: trackId or coverId is required");
  }
  const auto px = intOr(args, "px", 0);
  if (px != 0 && std::find(cover::kThumbnailSizes.begin(), cover::kThumbnailSizes.end(),
                           px) == cover::kThumbnailSizes.end()) {
    // 不悄悄回落到最接近的尺寸：px 写错了多半是调用方的 bug，缓存里本来就
    // 只有这两档，装作支持任意尺寸只会把问题推迟到看到糊图的时候。
    throw std::runtime_error("invalid_arg: px must be 0, 160 or 320");
  }

  std::optional<std::string> coverId;
  if (coverIdArg) {
    coverId = *coverIdArg;
  } else {
    auto track = db::getById(ctx.db(), *trackId);
    if (!track) {
      throw std::runtime_error("not_found: track " + *trackId);
    }
    // §6.2 的封面优先级：前两级（内嵌 / 同目录图片）在扫描时就决议好写进了
    // cover_id，这里只补第三级——自己没有就借同专辑其他曲目的。放在读这一侧
    // 而不是扫描时回填，是因为"同专辑谁有封面"会随后续扫描变化：扫描时回填的
    // 话，先扫到的那几首会永远停在"没有封面"。第四级（占位图）是 UI 的事。
    coverId = track->coverId;
    if (!coverId) {
      coverId = db::findAlbumCoverId(ctx.db(), track->albumArtist, track->album);
    }
  }
  if (!coverId) {
    return Json{{"path", nullptr}};
  }

  auto* covers = ctx.covers();
  if (covers == nullptr) {
    return Json{{"path", nullptr}};
  }

  auto path = covers->locate(*coverId, static_cast<int>(px));
  if (!path && px != 0) {
    // 缩略图没生成（原图是 stb 解不开的 webp，或者上次写到一半被打断）。
    // 原图总比没有强，尺寸交给 UI 自己缩。
    path = covers->locate(*coverId, 0);
  }
  if (!path) {
    // cover_id 在库里、文件却没了（用户手动清过缓存目录）。不报错：下次扫描
    // 会把它补回来，这中间 UI 显示占位图就好。coverId 直取的分支也是同一条
    // 路——聚合给的 id 与缓存失配时同样只表达"没有封面"，而不是一个错误。
    return Json{{"path", nullptr}};
  }
  return Json{{"path", path->string()}};
}

Json handleLyricsGet(CoreContext& ctx, const Json& args) {
  const auto trackId = requireString(args, "trackId");
  auto& db = ctx.db();
  auto track = db::getById(db, trackId);
  if (!track) {
    throw std::runtime_error("not_found: track " + trackId);
  }
  // 「没有歌词」是常态而不是错误：root 已被移除（保留曲目的那条分支）、
  // 文件不在了、两种来源都没有，统统回 source:null + 空行表。
  Json result{{"source", nullptr}, {"synced", false}, {"lines", Json::array()}};
  auto root = db::getRootById(db, track->rootId);
  if (!root) return result;

  auto loaded = meta::loadLyrics(scan::resolvePath(root->path, track->path));
  if (!loaded) return result;
  Json lines = Json::array();
  for (const auto& line : loaded->lyrics.lines) {
    lines.push_back(Json{{"timeMs", optToJson(line.timeMs)}, {"text", line.text}});
  }
  result["source"] = loaded->source;
  result["synced"] = loaded->lyrics.synced;
  result["lines"] = std::move(lines);
  return result;
}

} // namespace yinxia::core::ffi
