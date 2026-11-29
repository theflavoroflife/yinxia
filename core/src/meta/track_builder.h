#pragma once
#include <optional>
#include <string>

#include "db/repo_tracks.h"
#include "meta/tag_reader.h"
#include "scan/walker.h"

namespace yinxia::meta {

// design.md §14.4 `track_builder`：RawTags + stat 信息 → 可以直接喂给
// db::upsertFromScan 的一行。校验也在这里做（时长/码率的合法性）。
//
// 放在 meta/ 而不是 scan/ 是因为下载完成后的入库（§6.5 "完成后…入库"）走的是
// 同一套组装规则，只是 RawTags 来源不同。

struct BuildResult {
  db::ScanTrackInput input;
  // 文件里没读到任何可用文本标签，计入 root 级的 needs_meta 计数（§6.1）。
  bool needsMeta = false;
};

// tags 为空表示没读出标签（TagLib 不可用 / 文件损坏）——这不是错误，
// 照样入库，标题退回文件名。
BuildResult buildTrack(std::string_view rootId,
                       const scan::FileEntry& file,
                       const std::optional<RawTags>& tags);

} // namespace yinxia::meta
