#include "probe.h"

#include <algorithm>
#include <cctype>
#include <charconv>
#include <filesystem>
#include <string_view>
#include <system_error>

#include "process.h"
#include "util/json.h"

namespace yinxia::transcode {
namespace {

namespace fs = std::filesystem;

std::string toLowerAscii(std::string s) {
  std::transform(s.begin(), s.end(), s.begin(),
                 [](unsigned char c) { return static_cast<char>(std::tolower(c)); });
  return s;
}

/// ffprobe 把 sample_rate 之类的数字字段输出成**字符串**（"44100"），
/// 而 bits_per_raw_sample 有时又是数字。两种都收。
int readInt(const Json& node) {
  if (node.is_number_integer()) return node.get<int>();
  if (node.is_string()) {
    const auto s = node.get<std::string>();
    int value = 0;
    auto [ptr, ec] = std::from_chars(s.data(), s.data() + s.size(), value);
    if (ec == std::errc{} && ptr == s.data() + s.size()) return value;
  }
  return 0;
}

int readInt(const Json& obj, const char* key) {
  auto it = obj.find(key);
  return it == obj.end() ? 0 : readInt(*it);
}

/// 有损编解码器的名单。拿不准的（比如各种 wma 变体）一律当有损——
/// 判错成有损只会让我们多转一次 MP3，判错成无损会让一个 128k 的源
/// 被包成 FLAC，白占五倍空间还骗人。
bool isLossyCodec(const std::string& codec) {
  static constexpr std::string_view kLossless[] = {"flac", "alac",  "wavpack", "tta",
                                                   "ape",  "pcm",   "mlp",     "truehd",
                                                   "dsd",  "shorten"};
  for (auto name : kLossless) {
    if (codec.rfind(name, 0) == 0) return false; // pcm_s16le 这类带后缀的也算
  }
  return !codec.empty();
}

/// 大小写不敏感地取一个标签。ffprobe 原样回显容器里的键名，而 FLAC 写的是
/// `ARTIST`、MP3 写的是 `artist`、有些工具写的是 `Artist`——按固定大小写去找
/// 的结果是"有一半文件读不到艺术家"。
std::string readTag(const Json& tags, std::string_view wanted) {
  if (!tags.is_object()) return {};
  for (auto it = tags.begin(); it != tags.end(); ++it) {
    if (toLowerAscii(it.key()) != wanted) continue;
    if (it.value().is_string()) return it.value().get<std::string>();
  }
  return {};
}

} // namespace

std::vector<std::string> buildProbeArgs(const std::string& file) {
  return {
      "-v",            "error",         // 少了这个，banner 会混进 stdout 把 JSON 弄脏
      "-print_format", "json",
      "-show_streams",                  // 采样率、位深、封面流都在这儿
      "-show_format",                   // 时长和容器名
      "-i",            file,
  };
}

std::optional<SourceInfo> parseFfprobeJson(const std::string& json) {
  Json root;
  try {
    root = Json::parse(json);
  } catch (const std::exception&) {
    return std::nullopt;
  }
  if (!root.is_object()) return std::nullopt;

  auto streams = root.find("streams");
  if (streams == root.end() || !streams->is_array()) return std::nullopt;

  SourceInfo info;
  bool foundAudio = false;
  for (const auto& s : *streams) {
    if (!s.is_object()) continue;
    const auto typeIt = s.find("codec_type");
    const std::string type = typeIt != s.end() && typeIt->is_string() ? typeIt->get<std::string>() : "";

    if (type == "audio" && !foundAudio) {
      foundAudio = true;
      const auto nameIt = s.find("codec_name");
      if (nameIt != s.end() && nameIt->is_string()) {
        info.codec = toLowerAscii(nameIt->get<std::string>());
      }
      info.sampleRate = readInt(s, "sample_rate");
      // bits_per_raw_sample 才是"真实有效位数"（24bit FLAC 装在 s32 里时
      // bits_per_sample 会是 0 或 32）。拿不到再退回 bits_per_sample。
      info.bitsPerSample = readInt(s, "bits_per_raw_sample");
      if (info.bitsPerSample == 0) info.bitsPerSample = readInt(s, "bits_per_sample");
      info.lossy = isLossyCodec(info.codec);
    } else if (type == "video") {
      // 只认 attached_pic。音频文件里出现真正的视频流很少见，但真碰上时
      // 把它当封面 `-c:v copy` 进去会产出一个播放器读不懂的文件。
      const auto disp = s.find("disposition");
      if (disp != s.end() && disp->is_object() && readInt(*disp, "attached_pic") == 1) {
        info.hasCover = true;
        const auto coverIt = s.find("codec_name");
        if (coverIt != s.end() && coverIt->is_string()) {
          info.coverCodec = toLowerAscii(coverIt->get<std::string>());
        }
      }
    }
  }

  if (!foundAudio) return std::nullopt; // 没有音轨的文件不是我们要转的东西

  // 标签在 format.tags 里（容器级），少数格式只在流上有，两处都看。
  auto readFrom = [&](const Json& container) {
    auto tagsIt = container.find("tags");
    if (tagsIt == container.end()) return;
    // album_artist 优先：合辑里每首歌的 artist 都不一样，按它建目录会把一张
    // 专辑拆成十几个文件夹。
    if (info.artist.empty()) info.artist = readTag(*tagsIt, "album_artist");
    if (info.artist.empty()) info.artist = readTag(*tagsIt, "artist");
    if (info.album.empty()) info.album = readTag(*tagsIt, "album");
  };
  auto formatIt = root.find("format");
  if (formatIt != root.end() && formatIt->is_object()) readFrom(*formatIt);
  for (const auto& s : *streams) {
    if (s.is_object()) readFrom(s);
  }

  return info;
}

std::string ffprobeFor(const std::string& ffmpegPath) {
  if (ffmpegPath.empty()) return {};
  fs::path p(ffmpegPath);
  auto name = p.filename().string();
  // ffmpeg → ffprobe，ffmpeg.exe → ffprobe.exe。按前缀替换而不是硬拼名字，
  // 这样 `ffmpeg-7.1.exe` 这种自己改过名的也能跟着走。
  const auto pos = name.find("ffmpeg");
  if (pos == std::string::npos) return {};
  name.replace(pos, 6, "ffprobe");

  auto candidate = p.parent_path() / name;
  std::error_code ec;
  if (fs::is_regular_file(candidate, ec) && !ec) return candidate.string();
  return {};
}

std::optional<SourceInfo> probeFile(const std::string& ffprobePath, const std::string& file) {
  if (ffprobePath.empty()) return std::nullopt;
  auto r = runProcess(ffprobePath, buildProbeArgs(file));
  if (!r.ok()) return std::nullopt;
  return parseFfprobeJson(r.out);
}

} // namespace yinxia::transcode
