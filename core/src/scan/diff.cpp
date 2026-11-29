#include "scan/diff.h"

namespace yinxia::scan {

DiffResult diffAgainstIndex(const std::vector<FileEntry>& files,
                            const std::unordered_map<std::string, db::ScanIndexEntry>& index) {
  DiffResult result;
  result.seenPaths.reserve(files.size());
  for (const auto& file : files) {
    result.seenPaths.insert(file.relativePath);

    auto it = index.find(file.relativePath);
    if (it == index.end()) {
      result.changed.push_back({file, ChangeKind::kAdded, {}});
      continue;
    }

    const auto& known = it->second;
    if (known.deleted) {
      // 墓碑复活：即便 size/mtime 和当初一模一样也要重新走一遍 parse——
      // 墓碑期间封面缓存可能已经被清掉了，标签也未必还和库里存的一致。
      result.changed.push_back({file, ChangeKind::kRevived, known.id});
      continue;
    }

    if (known.size == file.size && known.mtime == file.mtime) {
      ++result.unchanged;
      continue;
    }
    result.changed.push_back({file, ChangeKind::kModified, known.id});
  }
  return result;
}

} // namespace yinxia::scan
