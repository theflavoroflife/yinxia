#include "meta/sparse_stream.h"

#ifndef YINXIA_NO_TAGLIB
#include <algorithm>
#include <cstring>

namespace yinxia::meta {
using Offset = TagLib::offset_t;
constexpr Offset kAlignment = 64 * 1024;
constexpr size_t kLimit = 8 * 1024 * 1024;

SparseStream::SparseStream(std::string name, Offset size, std::vector<Chunk> chunks)
    : name_(std::move(name)), size_(size), chunks_(std::move(chunks)) {
  std::stable_sort(chunks_.begin(), chunks_.end(), [](const auto& a, const auto& b) {
    return a.offset < b.offset;
  });
}

TagLib::ByteVector SparseStream::readBlock(size_t length) {
  const Offset available = size_ - cursor_;
  const Offset requested = static_cast<Offset>(std::min<size_t>(length, kLimit));
  const Offset count = std::min(available, requested);
  const Offset end = cursor_ + count;
  const bool oversized = length > kLimit && available > requested;
  // 损坏的标签可能宣称数 GB 的块，不向 TagLib 分配这么大的缓冲。
  if (oversized) {
    if (missing_.size() < 4096) missing_.emplace_back(cursor_, end + 1);
    return {};
  }
  TagLib::ByteVector bytes(static_cast<unsigned int>(count), 0);
  auto at = cursor_;
  for (const auto& chunk : chunks_) {
    const auto stop = std::min(end, chunk.offset + static_cast<Offset>(chunk.bytes.size()));
    if (stop <= at) continue;
    if (chunk.offset >= end) break;
    if (chunk.offset > at && missing_.size() < 4096)
      missing_.emplace_back(at, chunk.offset);
    at = std::max(at, chunk.offset);
    std::memcpy(bytes.data() + (at - cursor_), chunk.bytes.data() + (at - chunk.offset),
                static_cast<size_t>(stop - at));
    at = stop;
  }
  if (at < end && missing_.size() < 4096) missing_.emplace_back(at, end);
  cursor_ = end;
  return bytes;
}

void SparseStream::seek(Offset offset, TagLib::IOStream::Position origin) {
  const auto base = origin == Beginning ? 0 : origin == Current ? cursor_ : size_;
  cursor_ = base + std::clamp(offset, -base, size_ - base);
}

std::vector<SparseStream::Range> SparseStream::missing() const {
  auto sorted = missing_;
  for (auto& [start, end] : sorted) {
    start -= start % kAlignment;
    if (const auto remainder = end % kAlignment; remainder)
      end += std::min(size_ - end, kAlignment - remainder);
  }
  std::sort(sorted.begin(), sorted.end());
  std::vector<Range> merged;
  for (const auto& range : sorted) {
    if (!merged.empty() && merged.back().second >= range.first)
      merged.back().second = std::max(merged.back().second, range.second);
    else
      merged.push_back(range);
  }
  for (auto& [start, end] : merged) end -= start;
  return merged;
}
}
#endif
