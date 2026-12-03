#pragma once

// design.md §19.7：Dart 发起的远程扫描会话，全部由 dbMutex 串行访问。
#include "scan/diff.h"
#include "util/json.h"

namespace yinxia::core { class CoreContext; }

namespace yinxia::scan {
class RemoteScan {
 public:
  explicit RemoteScan(core::CoreContext& context) : ctx_(context) {}
  bool running() const { return !id_.empty(); }
  Json begin(const Json& args);
  Json diff(const Json& args);
  Json parse(const Json& args);
  Json folderCover(const Json& args);
  Json finish(const Json& args);
  Json status() const;
  bool cancel(std::string_view id);

 private:
  struct Pending { db::ScanTrackInput input; std::optional<std::string> locator; };
  void check(const Json& args, bool finishing = false) const;
  void flush();
  core::CoreContext& ctx_;
  std::string id_, rootId_;
  bool cancelled_ = false;
  int64_t began_ = 0, added_ = 0, updated_ = 0, skipped_ = 0, needsMeta_ = 0;
  std::unordered_set<std::string> seen_;
  std::unordered_map<std::string, db::ScanIndexEntry> index_;
  std::unordered_map<std::string, ChangedFile> changed_;
  std::vector<Pending> pending_;
};
}
