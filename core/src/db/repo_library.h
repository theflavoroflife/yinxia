#pragma once
#include <cstdint>
#include <optional>
#include <string>
#include <string_view>
#include <vector>

#include "db/connection.h"

namespace yinxia::db {

// design.md §4.2 的 library.stats / albums.query / artists.query / folders.query
// 背后的聚合查询。单独成文件而不是塞进 repo_tracks：那里是"tracks 这一行"的
// 增删改查，这里全是跨行聚合，两类查询的演进节奏不一样（聚合将来可能要加物化
// 缓存，行级 CRUD 不会）。
//
// 所有查询都只统计存活行（deleted_at IS NULL）——墓碑不该出现在用户看到的
// 统计数字里。

struct LibraryStats {
  int64_t tracks = 0;
  int64_t albums = 0;   // 去重后的 (album_artist, album) 组合数
  int64_t artists = 0;  // 去重后的 artist 数
  int64_t durationMs = 0;
  int64_t sizeBytes = 0;
};

struct AlbumRecord {
  std::string album;
  std::string albumArtist;
  int64_t trackCount = 0;
  int64_t durationMs = 0;
  std::optional<int64_t> year;          // 该专辑里最小的非空 year
  std::optional<std::string> coverId;   // 任取一首有封面的曲目的 cover_id
};

struct ArtistRecord {
  std::string artist;
  int64_t trackCount = 0;
  int64_t albumCount = 0;
  int64_t durationMs = 0;
};

// 目录树的一个节点。path 是相对所属 root 的路径（统一 '/'），根节点 path 为空。
// trackCount 只算**直接**挂在这个目录下的曲目，不含子目录——要总数就把子树加
// 起来，反过来"只想知道这一层有多少"就没法从累计值里拆回来了。
struct FolderNode {
  std::string name;
  std::string path;
  int64_t trackCount = 0;
  std::vector<FolderNode> children;
};

// rootId 为空表示统计整个库。
LibraryStats queryStats(Database& db, std::optional<std::string_view> rootId = std::nullopt);

struct AlbumPage {
  int64_t total = 0;
  std::vector<AlbumRecord> items;
};

struct ArtistPage {
  int64_t total = 0;
  std::vector<ArtistRecord> items;
};

// search 为空表示不过滤；非空时对专辑名/专辑艺术家做朴素 LIKE 子串匹配
// （和 repo_tracks::queryPage 的 search 保持一致，FTS5 留作后续统一处理）。
// 排序：album_artist, album 升序——和 ix_tracks_album 索引的列序一致。
AlbumPage queryAlbums(Database& db,
                       std::optional<std::string_view> search,
                       int64_t offset,
                       int64_t limit,
                       bool dedupe = false);

// 排序：artist 升序。
ArtistPage queryArtists(Database& db,
                         std::optional<std::string_view> search,
                         int64_t offset,
                         int64_t limit,
                         bool dedupe = false);

// 把某个根下所有曲目的相对路径拼成一棵目录树。查不到任何曲目时返回一个
// trackCount=0 的空根节点，而不是报错——空目录是合法状态。
FolderNode queryFolders(Database& db, std::string_view rootId);

// §6.2 封面优先级的**第三级**：这首歌自己没有封面时，借同专辑其他曲目的。
// (album_artist, album) 就是 §5.2 里专辑的身份（和 queryAlbums 的分组一致）。
//
// 两者**都**为空时返回 nullopt：那不是一张专辑，而是"所有没标签的歌"这一大堆，
// 随便挑一张封面挂上去会让几百首不相干的曲目共用同一张图。
// 结果按 path 取第一条，所以同一张专辑每次问到的都是同一张封面（否则 UI 上
// 同一个专辑的封面会随查询顺序抖动）。
std::optional<std::string> findAlbumCoverId(Database& db,
                                            std::string_view albumArtist,
                                            std::string_view album);

} // namespace yinxia::db
