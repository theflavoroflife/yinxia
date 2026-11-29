#include "options.h"

#include <algorithm>
#include <cctype>
#include <charconv>
#include <string_view>
#include <thread>

namespace yinxia::transcode {
namespace {

bool eq(std::string_view a, std::string_view b) { return a == b; }

/// 解析一个十进制整数。只接受**整串都是数字**的输入：`strtol` 会把
/// "8abc" 读成 8，那种宽容在这里是有害的——用户打错了就该知道。
std::optional<int> parseInt(std::string_view s) {
  if (s.empty()) return std::nullopt;
  int value = 0;
  auto* begin = s.data();
  auto* end = s.data() + s.size();
  auto [ptr, ec] = std::from_chars(begin, end, value);
  if (ec != std::errc{} || ptr != end) return std::nullopt;
  return value;
}

/// 解析期的"还没指定"状态。全部填完之后才塌缩成 Options。
///
/// 为什么要这一层：transcode.md §2.2 要求显式选项压过预设，而预设可能写在
/// 命令行的任何位置（`--quality vbr0 --preset walkman` 和反过来必须等价）。
/// 边读边往 Options 里写就做不到这一点——后面的预设会覆盖前面的显式值。
struct Pending {
  std::vector<std::string> inputs;
  std::optional<std::string> outDir;
  std::optional<Format> format;
  std::optional<Quality> quality;
  std::optional<int> flacLevel;
  std::optional<int> sampleRate;
  std::optional<int> bitDepth;
  std::optional<Structure> structure;
  std::optional<Preset> preset;
  std::optional<bool> overwrite;    // --overwrite
  std::optional<bool> skipExisting; // --skip-existing
  std::optional<int> jobs;
  bool dryRun = false;
  bool json = false;
  std::optional<std::string> ffmpeg;
};

ParseResult fail(std::string message) {
  ParseResult r;
  r.error = std::move(message);
  return r;
}

/// 预设展开成一组"如果用户没显式给，就用这个"的值。
void applyPreset(Preset preset, Pending& p) {
  switch (preset) {
    case Preset::Standard:
      if (!p.format) p.format = Format::Flac;
      if (!p.flacLevel) p.flacLevel = 8;
      break;
    case Preset::Walkman:
      // NW-WM1 系列：16bit FLAC + artist-album 目录结构 + 覆盖重跑。
      // 另外还有"内嵌 JPEG 封面、ID3v2.3/Vorbis 标签、单文件 <4GB 校验"
      // 三条，那些不是选项、是 job_runner 在 walkman 预设下的额外行为。
      if (!p.format) p.format = Format::Flac;
      if (!p.bitDepth) p.bitDepth = 16;
      if (!p.structure) p.structure = Structure::ArtistAlbum;
      if (!p.overwrite && !p.skipExisting) p.overwrite = true;
      break;
    case Preset::Compat:
      if (!p.format) p.format = Format::Mp3;
      if (!p.quality) p.quality = Quality::K320;
      break;
  }
}

ParseResult finish(Pending& p) {
  if (p.preset) applyPreset(*p.preset, p);

  Options o;
  o.inputs = std::move(p.inputs);
  o.outDir = p.outDir.value_or("");
  o.format = p.format.value_or(Format::Flac);
  o.preset = p.preset;

  // 质量的默认值取决于格式（transcode.md §2.1：320k for mp3 / 256k for aac），
  // 所以只能等格式定下来之后再填。
  if (p.quality) {
    o.quality = *p.quality;
  } else {
    o.quality = o.format == Format::Aac ? Quality::K256 : Quality::K320;
  }

  o.flacLevel = p.flacLevel.value_or(8);
  o.sampleRate = p.sampleRate;
  o.bitDepth = p.bitDepth;
  o.structure = p.structure.value_or(Structure::Flat);

  // 两个开关同时给是自相矛盾的，不猜，直接报错。
  if (p.overwrite.value_or(false) && p.skipExisting.value_or(false)) {
    return fail("--overwrite 与 --skip-existing 不能同时使用");
  }
  o.existing = p.overwrite.value_or(false) ? ExistingPolicy::Overwrite : ExistingPolicy::Skip;

  o.jobs = p.jobs.value_or(defaultJobs());
  o.dryRun = p.dryRun;
  o.json = p.json;
  o.ffmpeg = p.ffmpeg.value_or("");

  // —— 取值范围校验。放在最后统一做，错误消息才能说清实际拿到的是什么 ——
  if (o.inputs.empty()) return fail("缺少输入路径");
  if (o.flacLevel < 0 || o.flacLevel > 8) {
    return fail("--flac-level 必须在 0–8 之间");
  }
  if (o.bitDepth && *o.bitDepth != 16 && *o.bitDepth != 24) {
    return fail("--bit-depth 只能是 16 或 24");
  }
  if (o.sampleRate && *o.sampleRate <= 0) {
    return fail("--sample-rate 必须是正整数");
  }
  if (o.jobs < 1) return fail("--jobs 必须 >= 1");

  // vbr0 是 LAME 的 VBR 档，AAC 编码器没有对应概念；默默当成 256k 会让用户
  // 以为自己选的生效了。
  if (o.format == Format::Aac && o.quality == Quality::Vbr0) {
    return fail("--quality vbr0 只适用于 mp3");
  }

  ParseResult r;
  r.options = std::move(o);
  return r;
}

} // namespace

std::optional<Format> parseFormat(std::string_view s) {
  if (eq(s, "flac")) return Format::Flac;
  if (eq(s, "mp3")) return Format::Mp3;
  if (eq(s, "aac")) return Format::Aac;
  return std::nullopt;
}

std::optional<Quality> parseQuality(std::string_view s) {
  if (eq(s, "320k")) return Quality::K320;
  if (eq(s, "256k")) return Quality::K256;
  if (eq(s, "192k")) return Quality::K192;
  if (eq(s, "vbr0")) return Quality::Vbr0;
  return std::nullopt;
}

std::optional<Structure> parseStructure(std::string_view s) {
  if (eq(s, "flat")) return Structure::Flat;
  if (eq(s, "artist-album")) return Structure::ArtistAlbum;
  return std::nullopt;
}

std::optional<Preset> parsePreset(std::string_view s) {
  if (eq(s, "standard")) return Preset::Standard;
  if (eq(s, "walkman")) return Preset::Walkman;
  if (eq(s, "compat")) return Preset::Compat;
  return std::nullopt;
}

const char* formatName(Format f) {
  switch (f) {
    case Format::Flac: return "flac";
    case Format::Mp3: return "mp3";
    case Format::Aac: return "aac";
  }
  return "flac";
}

const char* qualityName(Quality q) {
  switch (q) {
    case Quality::K320: return "320k";
    case Quality::K256: return "256k";
    case Quality::K192: return "192k";
    case Quality::Vbr0: return "vbr0";
  }
  return "320k";
}

const char* structureName(Structure s) {
  return s == Structure::ArtistAlbum ? "artist-album" : "flat";
}

const char* presetName(Preset p) {
  switch (p) {
    case Preset::Standard: return "standard";
    case Preset::Walkman: return "walkman";
    case Preset::Compat: return "compat";
  }
  return "standard";
}

const char* extensionFor(Format f) {
  switch (f) {
    case Format::Flac: return ".flac";
    case Format::Mp3: return ".mp3";
    case Format::Aac: return ".m4a";
  }
  return ".flac";
}

bool isLossyExtension(std::string_view ext) {
  std::string lower(ext);
  std::transform(lower.begin(), lower.end(), lower.begin(),
                 [](unsigned char c) { return static_cast<char>(std::tolower(c)); });
  return lower == ".mp3" || lower == ".aac" || lower == ".m4a" || lower == ".ogg" ||
         lower == ".opus" || lower == ".wma";
}

int defaultJobs() {
  unsigned hw = std::thread::hardware_concurrency();
  if (hw == 0) return 1; // 查不出来就老实串行，别猜
  return std::max(1, static_cast<int>(hw / 2));
}

ParseResult parseArgs(const std::vector<std::string>& args) {
  // `--help` / `--version` 先于一切。放在主循环里的话，它们会被前一个
  // 取值选项吞掉（`--format --help` 变成"未知的 --format：--help"），
  // 而求助的人通常正是因为不知道怎么写才打的这一行。
  // `--` 之后是文件名，不参与这一轮扫描。
  for (const auto& a : args) {
    if (a == "--") break;
    if (a == "--help" || a == "-h") {
      ParseResult r;
      r.action = ParseAction::Help;
      return r;
    }
    if (a == "--version") {
      ParseResult r;
      r.action = ParseAction::Version;
      return r;
    }
  }

  Pending p;

  // 取下一个参数作为当前选项的值。缺值是最常见的手误，消息里要带上是哪个选项。
  auto needValue = [&](size_t& i, std::string_view name,
                       std::string& out) -> std::optional<ParseResult> {
    if (i + 1 >= args.size()) {
      return fail(std::string(name) + " 需要一个值");
    }
    out = args[++i];
    return std::nullopt;
  };

  for (size_t i = 0; i < args.size(); ++i) {
    const std::string& a = args[i];

    if (a == "-o" || a == "--out") {
      std::string v;
      if (auto e = needValue(i, a, v)) return *e;
      p.outDir = v;
    } else if (a == "-f" || a == "--format") {
      std::string v;
      if (auto e = needValue(i, a, v)) return *e;
      auto parsed = parseFormat(v);
      if (!parsed) return fail("未知的 --format：" + v + "（可选 flac/mp3/aac）");
      p.format = *parsed;
    } else if (a == "-q" || a == "--quality") {
      std::string v;
      if (auto e = needValue(i, a, v)) return *e;
      auto parsed = parseQuality(v);
      if (!parsed) return fail("未知的 --quality：" + v + "（可选 320k/256k/192k/vbr0）");
      p.quality = *parsed;
    } else if (a == "--flac-level") {
      std::string v;
      if (auto e = needValue(i, a, v)) return *e;
      auto n = parseInt(v);
      if (!n) return fail("--flac-level 需要一个整数，收到：" + v);
      p.flacLevel = *n;
    } else if (a == "--sample-rate") {
      std::string v;
      if (auto e = needValue(i, a, v)) return *e;
      auto n = parseInt(v);
      if (!n) return fail("--sample-rate 需要一个整数，收到：" + v);
      p.sampleRate = *n;
    } else if (a == "--bit-depth") {
      std::string v;
      if (auto e = needValue(i, a, v)) return *e;
      auto n = parseInt(v);
      if (!n) return fail("--bit-depth 需要一个整数，收到：" + v);
      p.bitDepth = *n;
    } else if (a == "--structure") {
      std::string v;
      if (auto e = needValue(i, a, v)) return *e;
      auto parsed = parseStructure(v);
      if (!parsed) return fail("未知的 --structure：" + v + "（可选 flat/artist-album）");
      p.structure = *parsed;
    } else if (a == "--preset") {
      std::string v;
      if (auto e = needValue(i, a, v)) return *e;
      auto parsed = parsePreset(v);
      if (!parsed) return fail("未知的 --preset：" + v + "（可选 standard/walkman/compat）");
      p.preset = *parsed;
    } else if (a == "--overwrite") {
      p.overwrite = true;
    } else if (a == "--skip-existing") {
      p.skipExisting = true;
    } else if (a == "-j" || a == "--jobs") {
      std::string v;
      if (auto e = needValue(i, a, v)) return *e;
      auto n = parseInt(v);
      if (!n) return fail("--jobs 需要一个整数，收到：" + v);
      p.jobs = *n;
    } else if (a == "--dry-run") {
      p.dryRun = true;
    } else if (a == "--json") {
      p.json = true;
    } else if (a == "--ffmpeg") {
      std::string v;
      if (auto e = needValue(i, a, v)) return *e;
      p.ffmpeg = v;
    } else if (a == "--") {
      // 之后全是输入路径。给以 `-` 开头的文件名留的后门。
      for (++i; i < args.size(); ++i) p.inputs.push_back(args[i]);
      break;
    } else if (a.size() > 1 && a[0] == '-') {
      return fail("未知选项：" + a);
    } else {
      p.inputs.push_back(a);
    }
  }

  return finish(p);
}

ParseResult parseArgs(int argc, const char* const* argv) {
  std::vector<std::string> args;
  args.reserve(argc > 0 ? static_cast<size_t>(argc - 1) : 0);
  for (int i = 1; i < argc; ++i) args.emplace_back(argv[i]);
  return parseArgs(args);
}

} // namespace yinxia::transcode
