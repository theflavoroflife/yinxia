#include "ndjson_writer.h"

#include <ostream>

#include "util/json.h"

namespace yinxia::transcode {

const char* errorCodeName(ErrorCode c) {
  switch (c) {
    case ErrorCode::DecodeFailed: return "decode_failed";
    case ErrorCode::UnsupportedFormat: return "unsupported_format";
    case ErrorCode::WriteFailed: return "write_failed";
    case ErrorCode::TooLarge: return "too_large";
    case ErrorCode::DrmProtected: return "drm_protected";
    case ErrorCode::Internal: return "internal";
  }
  return "internal";
}

namespace events {

Json job(const Options& options, int total, const std::string& outDir) {
  Json j{
      {"type", "job"},
      {"total", total},
      {"out", outDir},
      {"format", formatName(options.format)},
      {"quality", qualityName(options.quality)},
  };
  // 预设只是回显，没用预设时不发这个键，省得消费者要区分 null 和 "standard"。
  if (options.preset) j["preset"] = presetName(*options.preset);
  return j;
}

Json progress(int done, int total, const std::string& file) {
  return Json{{"type", "progress"}, {"done", done}, {"total", total}, {"file", file}};
}

Json done(const std::string& file, const std::string& out, int64_t bytes, int64_t ms) {
  return Json{{"type", "done"}, {"file", file}, {"out", out}, {"bytes", bytes}, {"ms", ms}};
}

Json skip(const std::string& file, const std::string& reason) {
  return Json{{"type", "skip"}, {"file", file}, {"reason", reason}};
}

Json error(const std::string& file, ErrorCode code, const std::string& message) {
  return Json{
      {"type", "error"}, {"file", file}, {"code", errorCodeName(code)}, {"message", message}};
}

Json summary(const Summary& s) {
  return Json{
      {"type", "summary"},
      {"done", s.done},
      {"skipped", s.skipped},
      {"failed", s.failed},
      {"total", s.total},
      {"elapsed_ms", s.elapsedMs},
  };
}

} // namespace events

NdjsonWriter::NdjsonWriter(std::ostream& out) : out_(out) {}

NdjsonWriter::~NdjsonWriter() {
  if (!summaryWritten_) {
    // 契约是"必须输出且仅输出一条 summary"（transcode.md §3）。走到这里
    // 说明任务没有正常收尾（异常、提前 return），但消费者还在等那一行——
    // 读不到 summary 的 UI 会把进度条永远停在那儿。
    summary(Summary{});
  }
}

void NdjsonWriter::writeLine(const std::string& json) {
  // 每条事件一行、立刻 flush：消费者是在逐行读管道，攒在缓冲区里的进度
  // 等于没有进度。
  out_ << json << '\n';
  out_.flush();
}

void NdjsonWriter::job(const Options& options, int total, const std::string& outDir) {
  writeLine(dumpJson(events::job(options, total, outDir)));
}

void NdjsonWriter::progress(int done, int total, const std::string& file) {
  writeLine(dumpJson(events::progress(done, total, file)));
}

void NdjsonWriter::done(const std::string& file, const std::string& out, int64_t bytes,
                        int64_t ms) {
  writeLine(dumpJson(events::done(file, out, bytes, ms)));
}

void NdjsonWriter::skip(const std::string& file, const std::string& reason) {
  writeLine(dumpJson(events::skip(file, reason)));
}

void NdjsonWriter::error(const std::string& file, ErrorCode code, const std::string& message) {
  writeLine(dumpJson(events::error(file, code, message)));
}

void NdjsonWriter::summary(const Summary& s) {
  if (summaryWritten_) return;
  summaryWritten_ = true;
  writeLine(dumpJson(events::summary(s)));
}

} // namespace yinxia::transcode
