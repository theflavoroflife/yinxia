#include "db/repo_library.h"

#include <algorithm>
#include <string>

namespace yinxia::db {
namespace {

// LIKE 的通配符目前不转义（同 repo_tracks::queryPage 的 search）：用户输入里的
// '%' / '_' 会被当成通配符。等 FTS5 落地时这块一起换掉，不在这里单独补一套
// 转义逻辑——两处行为不一致比两处都朴素更难排查。
std::string likePattern(std::string_view search) {
  return "%" + std::string(search) + "%";
}

// 在 tree 下按 segments 逐层下钻，不存在就建；返回最后一层节点。
FolderNode* descend(FolderNode& root, const std::vector<std::string>& segments) {
  FolderNode* node = &root;
  std::string path;
  for (const auto& seg : segments) {
    path = path.empty() ? seg : path + "/" + seg;
    auto it = std::find_if(node->children.begin(), node->children.end(),
                           [&](const FolderNode& c) { return c.name == seg; });
    if (it == node->children.end()) {
      FolderNode child;
      child.name = seg;
      child.path = path;
      node->children.push_back(std::move(child));
      node = &node->children.back();
    } else {
      node = &*it;
    }
  }
  return node;
}

// "Artist/Album/01.flac" -> ["Artist", "Album"]（丢掉最后一段文件名）。
std::vector<std::string> parentSegments(std::string_view path) {
  std::vector<std::string> segs;
  size_t start = 0;
  while (true) {
    auto slash = path.find('/', start);
    if (slash == std::string_view::npos) break; // 最后一段是文件名，不要
    if (slash > start) segs.emplace_back(path.substr(start, slash - start));
    start = slash + 1;
  }
  return segs;
}

void sortTree(FolderNode& node) {
  std::sort(node.children.begin(), node.children.end(),
            [](const FolderNode& a, const FolderNode& b) { return a.name < b.name; });
  for (auto& c : node.children) sortTree(c);
}

} // namespace

LibraryStats queryStats(Database& db, std::optional<std::string_view> rootId) {
  std::string sql =
      "SELECT COUNT(*), "
      "       COUNT(DISTINCT album_artist || char(31) || album), "
      "       COUNT(DISTINCT artist), "
      "       COALESCE(SUM(duration_ms), 0), "
      "       COALESCE(SUM(size), 0) "
      "FROM tracks WHERE deleted_at IS NULL";
  if (rootId) sql += " AND root_id = ?";

  auto st = db.prepare(sql);
  if (rootId) st.bindText(1, *rootId);

  LibraryStats s;
  if (st.step()) {
    s.tracks = st.columnInt64(0);
    s.albums = st.columnInt64(1);
    s.artists = st.columnInt64(2);
    s.durationMs = st.columnInt64(3);
    s.sizeBytes = st.columnInt64(4);
  }
  return s;
}

AlbumPage queryAlbums(Database& db,
                       std::optional<std::string_view> search,
                       int64_t offset,
                       int64_t limit,
                       bool dedupe) {
  const std::string source = dedupe
      ? "(SELECT * FROM (SELECT t.*, ROW_NUMBER() OVER (PARTITION BY "
        "COALESCE(t.group_key, 'id:' || t.id) ORDER BY "
        "EXISTS(SELECT 1 FROM track_cache c WHERE c.track_id=t.id AND c.src_mtime=t.mtime) DESC, "
        "COALESCE(r.priority,100) ASC,t.bitrate DESC,t.id ASC) AS __row FROM tracks t "
        "LEFT JOIN roots r ON r.id=t.root_id WHERE t.deleted_at IS NULL) WHERE __row=1)"
      : "tracks";
  const std::string where =
      std::string("WHERE deleted_at IS NULL") +
      (search ? " AND (album LIKE ? OR album_artist LIKE ?)" : "");

  AlbumPage page;
  {
    // total 是"有多少个分组"，所以要把 GROUP BY 包一层再数，不能直接 COUNT(*)。
    auto st = db.prepare("SELECT COUNT(*) FROM (SELECT 1 FROM " + source + " " + where +
                         " GROUP BY album_artist, album)");
    if (search) {
      auto pat = likePattern(*search);
      st.bindText(1, pat);
      st.bindText(2, pat);
    }
    if (st.step()) page.total = st.columnInt64(0);
  }

  auto st = db.prepare(
      "SELECT album, album_artist, COUNT(*), COALESCE(SUM(duration_ms), 0), MIN(year), MAX(cover_id) "
      "FROM " + source + " " + where +
      " GROUP BY album_artist, album ORDER BY album_artist ASC, album ASC LIMIT ? OFFSET ?");
  int idx = 1;
  if (search) {
    auto pat = likePattern(*search);
    st.bindText(idx++, pat);
    st.bindText(idx++, pat);
  }
  st.bindInt64(idx++, limit);
  st.bindInt64(idx, offset);

  while (st.step()) {
    AlbumRecord a;
    a.album = st.columnText(0);
    a.albumArtist = st.columnText(1);
    a.trackCount = st.columnInt64(2);
    a.durationMs = st.columnInt64(3);
    if (!st.columnIsNull(4)) a.year = st.columnInt64(4);
    if (!st.columnIsNull(5)) a.coverId = st.columnText(5);
    page.items.push_back(std::move(a));
  }
  return page;
}

ArtistPage queryArtists(Database& db,
                         std::optional<std::string_view> search,
                         int64_t offset,
                         int64_t limit,
                         bool dedupe) {
  const std::string source = dedupe
      ? "(SELECT * FROM (SELECT t.*, ROW_NUMBER() OVER (PARTITION BY "
        "COALESCE(t.group_key, 'id:' || t.id) ORDER BY "
        "EXISTS(SELECT 1 FROM track_cache c WHERE c.track_id=t.id AND c.src_mtime=t.mtime) DESC, "
        "COALESCE(r.priority,100) ASC,t.bitrate DESC,t.id ASC) AS __row FROM tracks t "
        "LEFT JOIN roots r ON r.id=t.root_id WHERE t.deleted_at IS NULL) WHERE __row=1)"
      : "tracks";
  const std::string where =
      std::string("WHERE deleted_at IS NULL") + (search ? " AND artist LIKE ?" : "");

  ArtistPage page;
  {
    auto st = db.prepare("SELECT COUNT(DISTINCT artist) FROM " + source + " " + where);
    if (search) st.bindText(1, likePattern(*search));
    if (st.step()) page.total = st.columnInt64(0);
  }

  auto st = db.prepare(
      "SELECT artist, COUNT(*), COUNT(DISTINCT album_artist || char(31) || album), "
      "       COALESCE(SUM(duration_ms), 0) "
      "FROM " + source + " " + where + " GROUP BY artist ORDER BY artist ASC LIMIT ? OFFSET ?");
  int idx = 1;
  if (search) st.bindText(idx++, likePattern(*search));
  st.bindInt64(idx++, limit);
  st.bindInt64(idx, offset);

  while (st.step()) {
    ArtistRecord a;
    a.artist = st.columnText(0);
    a.trackCount = st.columnInt64(1);
    a.albumCount = st.columnInt64(2);
    a.durationMs = st.columnInt64(3);
    page.items.push_back(std::move(a));
  }
  return page;
}

FolderNode queryFolders(Database& db, std::string_view rootId) {
  // 按目录分组在 SQL 里做不干净（SQLite 没有现成的"取路径前缀"函数，rtrim 那套
  // 写法又难读），所以这里把相对路径拉回来在内存里建树。一个根下的 path 数量
  // 级别是曲目数，1 万首也就几百 KB，可以接受。
  auto st = db.prepare(
      "SELECT path FROM tracks WHERE root_id = ? AND deleted_at IS NULL ORDER BY path ASC");
  st.bindText(1, rootId);

  FolderNode root;
  while (st.step()) {
    auto path = st.columnText(0);
    auto* node = descend(root, parentSegments(path));
    ++node->trackCount;
  }
  sortTree(root);
  return root;
}

std::optional<std::string> findAlbumCoverId(Database& db, std::string_view albumArtist,
                                            std::string_view album) {
  if (albumArtist.empty() && album.empty()) return std::nullopt;

  auto st = db.prepare(
      "SELECT cover_id FROM tracks "
      "WHERE deleted_at IS NULL AND cover_id IS NOT NULL "
      "  AND album_artist = ? AND album = ? "
      "ORDER BY path ASC LIMIT 1");
  st.bindText(1, albumArtist);
  st.bindText(2, album);
  if (!st.step()) return std::nullopt;
  return st.columnText(0);
}

} // namespace yinxia::db
