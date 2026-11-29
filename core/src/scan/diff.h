#pragma once
#include <cstdint>
#include <string>
#include <unordered_map>
#include <unordered_set>
#include <vector>

#include "db/repo_tracks.h"
#include "scan/walker.h"

namespace yinxia::scan {

// design.md §6.1 流水线第二段：把 walk 出来的文件和库里的 (root_id, path) 比对，
// size/mtime 都没变的直接跳过——这是"二次启动仅 stat、< 3s"的全部秘密。
//
// 纯函数，不碰数据库：索引由调用方用 db::loadScanIndex 一次性读好。这样这一段
// 可以脱离 sqlite 单测，也便于以后把它挪到 walk 线程里边走边比。

enum class ChangeKind {
  kAdded,     // 库里没有这条 path
  kModified,  // 有，但 size 或 mtime 变了
  kRevived,   // 有，是墓碑行（文件删了又回来）——必须重新读标签
};

struct ChangedFile {
  FileEntry file;
  ChangeKind kind = ChangeKind::kAdded;
  // kAdded 时为空；另两种情况是库里已有的 track id，供调用方做封面等关联清理。
  std::string existingId;
};

struct DiffResult {
  // 需要进入 parse 阶段的文件，顺序与 walk 的输出一致。
  std::vector<ChangedFile> changed;
  // size/mtime 都没变、也没被软删的文件数。只做统计，不进 parse。
  int64_t unchanged = 0;
  // 这次确实看到的全部 path（含 unchanged），直接喂给 db::softDeleteMissing。
  // 注意：walk 被取消时这个集合是不完整的，调用方**不能**拿它去打墓碑，
  // 否则会把没来得及扫到的曲目全删掉（§6.1 "取消后已完成部分保留"）。
  std::unordered_set<std::string> seenPaths;
};

DiffResult diffAgainstIndex(const std::vector<FileEntry>& files,
                            const std::unordered_map<std::string, db::ScanIndexEntry>& index);

} // namespace yinxia::scan
