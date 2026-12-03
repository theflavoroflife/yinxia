#pragma once

// design.md §19.7：只读的 TagLib 字节视图。记录没有下载的区间，不碰网络。
#ifndef YINXIA_NO_TAGLIB
#include <taglib/tiostream.h>
#include <string>
#include <utility>
#include <vector>

namespace yinxia::meta {
class SparseStream final : public TagLib::IOStream {
 public:
  struct Chunk { TagLib::offset_t offset; std::string bytes; };
  using Range = std::pair<TagLib::offset_t, TagLib::offset_t>;
  SparseStream(std::string name, TagLib::offset_t size, std::vector<Chunk> chunks);
  TagLib::FileName name() const override { return name_.c_str(); }
  TagLib::ByteVector readBlock(size_t length) override;
  void writeBlock(const TagLib::ByteVector&) override {}
  void insert(const TagLib::ByteVector&, TagLib::offset_t, size_t) override {}
  void removeBlock(TagLib::offset_t, size_t) override {}
  bool readOnly() const override { return true; }
  bool isOpen() const override { return true; }
  void seek(TagLib::offset_t offset, Position origin) override;
  TagLib::offset_t tell() const override { return cursor_; }
  TagLib::offset_t length() override { return size_; }
  void truncate(TagLib::offset_t) override {}
  std::vector<Range> missing() const;

 private:
  std::string name_;
  TagLib::offset_t size_;
  TagLib::offset_t cursor_ = 0;
  std::vector<Chunk> chunks_;
  std::vector<Range> missing_;
};
}
#endif
