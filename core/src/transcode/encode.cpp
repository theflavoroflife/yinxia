#include "encode.h"

#include <algorithm>
#include <cctype>
#include <cstdlib>
#include <filesystem>
#include <string_view>
#include <system_error>

#ifdef _WIN32
#ifndef NOMINMAX
#define NOMINMAX
#endif
#include <windows.h>
#else
#include <unistd.h>
#endif

namespace yinxia::transcode {
namespace {

namespace fs = std::filesystem;

/// 当前进程 exe 所在的目录（App 是 yinxia.exe，命令行是 yinxia-transcode）。
/// 拿不到返回空。
fs::path executableDir() {
#ifdef _WIN32
  std::wstring buf(32768, L'\0');
  const DWORD n = GetModuleFileNameW(nullptr, buf.data(), static_cast<DWORD>(buf.size()));
  if (n == 0 || n >= buf.size()) return {};
  buf.resize(n);
  return fs::path(buf).parent_path();
#else
  std::error_code ec;
  auto self = fs::read_symlink("/proc/self/exe", ec);
  return ec ? fs::path{} : self.parent_path();
#endif
}

std::string toLowerAscii(std::string s) {
  std::transform(s.begin(), s.end(), s.begin(),
                 [](unsigned char c) { return static_cast<char>(std::tolower(c)); });
  return s;
}

/// MP3/AAC 的上限。transcode.md §1：「采样率高于 48 kHz 且输出为 MP3/AAC 时，
/// 自动降到 48 kHz」。不是技术上必须（LAME 能吃 96k），但 320kbps 去编 96kHz
/// 只是把码率摊薄，而很多车机对 48k 以上的 MP3 干脆不认。
constexpr int kLossyMaxSampleRate = 48000;

/// 质量选项翻译成 ffmpeg 参数。VBR 走的是另一个开关（`-q:a`），不是码率，
/// 所以返回的是整段参数而不是一个数字。
void appendQualityArgs(Quality q, std::vector<std::string>& out) {
  switch (q) {
    case Quality::Vbr0:
      // LAME 的 V0：平均 ~245kbps，听感上和 320 CBR 没区别，体积小两成。
      out.emplace_back("-q:a");
      out.emplace_back("0");
      return;
    case Quality::K320:
      out.emplace_back("-b:a");
      out.emplace_back("320k");
      return;
    case Quality::K256:
      out.emplace_back("-b:a");
      out.emplace_back("256k");
      return;
    case Quality::K192:
      out.emplace_back("-b:a");
      out.emplace_back("192k");
      return;
  }
}

bool isExecutable(const fs::path& p) {
  std::error_code ec;
  return fs::is_regular_file(p, ec) && !ec;
}

} // namespace

std::optional<int> resolveSampleRate(const Options& options, const SourceInfo& source) {
  if (options.sampleRate) return options.sampleRate;
  // FLAC 保留原采样率：无损的意义就在于不动数据。
  if (options.format == Format::Flac) return std::nullopt;
  // 源采样率未知（探测失败）时不猜。ffmpeg 自己会保持原值，
  // 比我们拍一个 48000 上去安全。
  if (source.sampleRate > kLossyMaxSampleRate) return kLossyMaxSampleRate;
  return std::nullopt;
}

std::optional<int> resolveBitDepth(const Options& options, const SourceInfo& source) {
  // 位深只对 FLAC 有意义——有损编码器内部是浮点，写 `-sample_fmt s16` 只会
  // 让 ffmpeg 报「不支持的采样格式」。
  if (options.format != Format::Flac) return std::nullopt;
  if (options.bitDepth) return options.bitDepth;
  (void)source; // 源位深未知也没关系，不写 `-sample_fmt` 就是保持原值
  return std::nullopt;
}

bool codecMatchesFormat(const std::string& codec, Format format) {
  const auto c = toLowerAscii(codec);
  switch (format) {
    case Format::Flac: return c == "flac";
    case Format::Mp3: return c == "mp3" || c == "mp3float";
    case Format::Aac: return c == "aac";
  }
  return false;
}

bool canCopyInsteadOfEncode(const Options& options, const SourceInfo& source) {
  if (!codecMatchesFormat(source.codec, options.format)) return false;
  // 任何会改变音频数据的选项都让复制失效。注意这里判断的是「用户是否显式
  // 要求过」，而不是「结果是否恰好一样」：`--bit-depth 16` 碰上一个本来就是
  // 16bit 的源，结果确实一样，但判断源的真实位深要靠探测，探测不准就会悄悄
  // 跳过一次该做的转换。宁可多编一次。
  if (options.sampleRate || options.bitDepth) return false;
  if (resolveSampleRate(options, source)) return false;
  // FLAC 的压缩级别改了，重压一遍是有意义的（级别 8 的文件更小）。
  if (options.format == Format::Flac && options.flacLevel != 8) return false;
  // 有损格式即使编码器相同，码率也可能不同，而源码率我们未必知道。
  // 直接复制一个 128k 的 mp3 当成「320k 已完成」是在骗人。
  if (options.format != Format::Flac) return false;
  return true;
}

std::vector<std::string> buildEncodeArgs(const Options& options, const SourceInfo& source,
                                         const std::string& input, const std::string& output) {
  std::vector<std::string> a;

  // -nostdin：ffmpeg 默认会抢 stdin，批量跑的时候它读到的是下一个循环的输入，
  //   表现是「跑着跑着卡住了」。
  // -loglevel error：stderr 只留真正的错误，`error.message` 直接拿它当内容。
  // -y：覆盖判断在 job_runner 里已经做过了（§5 的 skip/overwrite 策略），
  //   走到这里就是确定要写；不给 -y 的话 ffmpeg 会弹交互式提问然后挂死。
  a.emplace_back("-hide_banner");
  a.emplace_back("-nostdin");
  a.emplace_back("-loglevel");
  a.emplace_back("error");
  a.emplace_back("-y");
  a.emplace_back("-i");
  a.emplace_back(input);

  // §5「元数据与封面原样保留；封面不存在时不生成」。
  // 显式 -map 而不是靠默认行为：ffmpeg 的默认只选「最好的一条音轨」，
  // 带封面的文件会被整条丢掉。
  a.emplace_back("-map");
  a.emplace_back("0:a:0");
  if (source.hasCover) {
    a.emplace_back("-map");
    a.emplace_back("0:v:0");
    // Walkman 只显示 JPEG 封面（§2.2）：walkman 预设下 PNG 之类的封面重编成
    // JPEG；编码未知（没探到）也重编——多一次小图编码，换一个确定的结果。
    // 其余预设原样复制（§5「封面原样保留」）。
    const bool toJpeg = options.preset == Preset::Walkman && source.coverCodec != "mjpeg";
    a.emplace_back("-c:v");
    a.emplace_back(toJpeg ? "mjpeg" : "copy");
    a.emplace_back("-disposition:v");
    a.emplace_back("attached_pic");
  }
  a.emplace_back("-map_metadata");
  a.emplace_back("0");

  if (auto hz = resolveSampleRate(options, source)) {
    a.emplace_back("-ar");
    a.emplace_back(std::to_string(*hz));
  }

  // 每种格式都显式写 `-f`。ffmpeg 默认按输出扩展名猜容器，而我们先写的是
  // `xxx.flac.part`（见 job_runner 里"先写临时文件再改名"的理由），
  // 它猜不出来就直接报 "Unable to find a suitable output format"。
  switch (options.format) {
    case Format::Flac:
      a.emplace_back("-c:a");
      a.emplace_back("flac");
      a.emplace_back("-compression_level");
      a.emplace_back(std::to_string(options.flacLevel));
      if (auto bits = resolveBitDepth(options, source)) {
        // ffmpeg 的 flac 编码器只接受 s16 和 s32 两种采样格式，24bit 用 s32
        // 承载、再用 bits_per_raw_sample 告诉它实际有效位数。只写 s32 的话
        // 出来的是 32bit FLAC，很多播放器（包括 Walkman）直接不认。
        a.emplace_back("-sample_fmt");
        a.emplace_back(*bits == 16 ? "s16" : "s32");
        if (*bits != 16) {
          a.emplace_back("-bits_per_raw_sample");
          a.emplace_back("24");
        }
      }
      a.emplace_back("-f");
      a.emplace_back("flac");
      break;
    case Format::Mp3:
      a.emplace_back("-c:a");
      a.emplace_back("libmp3lame");
      appendQualityArgs(options.quality, a);
      // ID3v2.3 而不是 ffmpeg 默认的 v2.4：§2.2 的 walkman 预设明写了这一条，
      // 而车机和老设备同样只认 v2.3。两边都要的东西就不必做成选项。
      a.emplace_back("-id3v2_version");
      a.emplace_back("3");
      a.emplace_back("-write_id3v1");
      a.emplace_back("1");
      a.emplace_back("-f");
      a.emplace_back("mp3");
      break;
    case Format::Aac:
      a.emplace_back("-c:a");
      a.emplace_back("aac");
      appendQualityArgs(options.quality, a);
      // 封装成 .m4a 而不是裸 ADTS（§1）。
      a.emplace_back("-f");
      a.emplace_back("mp4");
      // 流式 moov：没有这个，中途被打断的文件连头都读不出来。
      a.emplace_back("-movflags");
      a.emplace_back("+faststart");
      break;
  }

  a.emplace_back(output);
  return a;
}

std::string formatCommand(const std::vector<std::string>& argv) {
  std::string out;
  for (const auto& item : argv) {
    if (!out.empty()) out += ' ';
    const bool needsQuote = item.empty() || item.find_first_of(" \t\"") != std::string::npos;
    if (!needsQuote) {
      out += item;
      continue;
    }
    out += '"';
    for (char c : item) {
      if (c == '"') out += '\\';
      out += c;
    }
    out += '"';
  }
  return out;
}

std::string findFfmpeg(const std::string& explicitPath) {
  if (!explicitPath.empty()) {
    // 显式给了就只认这一个。找不到让调用方报「ffmpeg 未找到」，
    // 总好过悄悄换成 PATH 里版本不同的那个。
    return isExecutable(fs::path(explicitPath)) ? explicitPath : std::string{};
  }

  if (const char* env = std::getenv("YINXIA_FFMPEG"); env && *env) {
    // 环境变量的地位和 --ffmpeg 一样：给了就不回退。
    return isExecutable(fs::path(env)) ? std::string(env) : std::string{};
  }

#ifdef _WIN32
  constexpr char kSep = ';';
  static constexpr std::string_view kNames[] = {"ffmpeg.exe", "ffmpeg"};
#else
  constexpr char kSep = ':';
  static constexpr std::string_view kNames[] = {"ffmpeg"};
#endif

  // 第三站（transcode.md §2.1「自动查找」）：和 exe 放在一起的那份。安装包把 ffmpeg 随 App
  // 一起带上时就在这儿，不该要求用户再去改 PATH。
  if (const auto dir = executableDir(); !dir.empty()) {
    for (auto name : kNames) {
      auto candidate = dir / std::string(name);
      if (isExecutable(candidate)) return candidate.string();
    }
  }

  const char* path = std::getenv("PATH");
  if (!path) return {};

  std::string_view rest(path);
  while (!rest.empty()) {
    const auto pos = rest.find(kSep);
    const auto dir = rest.substr(0, pos);
    rest = pos == std::string_view::npos ? std::string_view{} : rest.substr(pos + 1);
    if (dir.empty()) continue;
    for (auto name : kNames) {
      auto candidate = fs::path(std::string(dir)) / std::string(name);
      if (isExecutable(candidate)) return candidate.string();
    }
  }
  return {};
}

} // namespace yinxia::transcode
