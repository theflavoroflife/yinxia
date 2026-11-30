#include "plan.h"

#include <algorithm>
#include <array>
#include <cctype>
#include <system_error>
#include <utility>

#include "util/paths.h"

namespace yinxia::transcode {
namespace {

namespace fs = std::filesystem;

std::string toLowerAscii(std::string s) {
  std::transform(s.begin(), s.end(), s.begin(),
                 [](unsigned char c) { return static_cast<char>(std::tolower(c)); });
  return s;
}

/// 相对路径统一用 `/`。NDJSON 要进 UI，Windows 的反斜杠在 JSON 里还得转义，
/// 读起来是 `"Artist\\Album\\01.flac"`，没必要。
std::string toSlash(const fs::path& p) {
  auto s = p.generic_string();
  return s;
}

} // namespace

bool isAudioExtension(std::string_view ext) {
  static constexpr std::array<std::string_view, 12> kAudio = {
      ".flac", ".mp3", ".m4a", ".aac", ".wav", ".ogg",
      ".opus", ".wma", ".ape", ".alac", ".aiff", ".wv"};
  const auto lower = toLowerAscii(std::string(ext));
  return std::find(kAudio.begin(), kAudio.end(), lower) != kAudio.end();
}

bool isDrmExtension(std::string_view ext) {
  const auto lower = toLowerAscii(std::string(ext));
  if (lower == ".mflac" || lower == ".mgg" || lower == ".kgm" || lower == ".ncm") return true;
  // `.qmc*` 是一整族（qmc0 / qmc3 / qmcflac / qmcogg …），按前缀认。
  return lower.rfind(".qmc", 0) == 0;
}

std::filesystem::path defaultOutDir(const std::vector<std::string>& inputs, Format format) {
  if (inputs.empty()) return {};
  std::error_code ec;
  fs::path first(inputs.front());
  // 输入是文件时取它所在的目录；是目录就用它自己。
  fs::path dir = fs::is_directory(first, ec) && !ec ? first : first.parent_path();
  if (dir.empty()) dir = fs::current_path(ec);
  // 去掉结尾的分隔符，否则 filename() 是空的，拼出来的是 `Album/_flac`。
  if (dir.filename().empty()) dir = dir.parent_path();

  const std::string name = dir.filename().string();
  if (name.empty()) {
    // 输入就是盘符根（`D:\`）这类没有名字的目录。往它下面开一个新目录，
    // 总好过在上一层乱放——`D:\` 的上一层不存在。
    return dir / (std::string("converted_") + formatName(format));
  }
  return dir.parent_path() / (name + "_" + formatName(format));
}

CollectResult collectInputs(const std::vector<std::string>& inputs) {
  CollectResult result;
  std::error_code ec;

  for (const auto& raw : inputs) {
    fs::path p(raw);
    const auto status = fs::status(p, ec);
    if (ec || !fs::exists(status)) {
      result.error = "输入路径不存在或不可读：" + raw;
      return result;
    }

    if (fs::is_regular_file(status)) {
      // 单文件输入：相对名就是文件名本身，没有"输入根"可言。
      // 注意这里**不**过滤扩展名——用户点名要转的文件就该转，哪怕扩展名
      // 没在我们的名单里（真不行会在探测或编码阶段报出来）。
      result.entries.push_back({p, p.filename().generic_string()});
      continue;
    }

    if (!fs::is_directory(status)) {
      result.error = "既不是文件也不是目录：" + raw;
      return result;
    }

    // 目录递归。枚举走 util::listDirectory：fs::recursive_directory_iterator
    // 底层就是那个会静默枚举 CWD 的 directory_iterator（见 util/paths.h），
    // 深层输入目录会收进错误的文件清单。读不动的子目录跳过——
    // skip_permission_denied 的语义保留：一个读不了的子目录不该让整批任务
    // 失败，而 §2.3 的退出码 3 是留给"用户给的路径本身有问题"的。
    std::vector<std::pair<fs::path, std::string>> pending;
    pending.emplace_back(p, std::string());
    while (!pending.empty()) {
      auto [cur, relPrefix] = std::move(pending.back());
      pending.pop_back();
      std::error_code iterEc;
      for (const auto& entry : util::listDirectory(cur, iterEc)) {
        const fs::path full = cur / entry.name;
        if (entry.isDirectory) {
          // 目录联接 / 符号链接不跟：指回上层的那种会让这里无限递归，
          // 指到别处的会把用户没选的目录也收进来。和扫描器默认不跟链接一致。
          if (entry.isSymlink) continue;
          pending.emplace_back(full, relPrefix + entry.name.string() + "/");
          continue;
        }
        const auto ext = entry.name.extension().string();
        if (!isAudioExtension(ext) && !isDrmExtension(ext)) continue;
        // DRM 文件照样收进来：用户需要看到那条 `drm_protected`，
        // 悄悄过滤掉只会让人以为"这些歌不知道哪儿去了"。
        result.entries.push_back({full, relPrefix + entry.name.string()});
      }
    }
  }

  // 顺序稳定，中断重跑时进度推进方式一致。
  std::sort(result.entries.begin(), result.entries.end(),
            [](const InputEntry& a, const InputEntry& b) { return a.path < b.path; });
  return result;
}

std::string longPath(const std::filesystem::path& p) {
  // ffmpeg / ffprobe 是外部进程，参数只能给窄串；长度判定和前缀拼装统一在
  // util::win32Extended 里（那边还有 fs 调用方，这里只是转成 UTF-8 喂命令行）。
  // 非 Windows 上它是恒等，这里也就原样返回。
  return util::win32Extended(p).string();
}

std::filesystem::path NameRegistry::take(const std::filesystem::path& desired) {
  // 大小写不敏感地比：Windows 和 macOS 的默认文件系统都是，
  // 在 Linux 上多判一次重名只会多一个 ` (2)`，而判漏了会少一个文件。
  auto key = toLowerAscii(desired.generic_string());
  if (used_.insert(key).second) return desired;

  const auto parent = desired.parent_path();
  const auto stem = desired.stem().string();
  const auto ext = desired.extension().string();
  for (int n = 2; n < 10000; ++n) {
    auto candidate = parent / (stem + " (" + std::to_string(n) + ")" + ext);
    if (used_.insert(toLowerAscii(candidate.generic_string())).second) return candidate;
  }
  return desired; // 一万个重名，放弃挣扎
}

namespace {
/// 输入和输出可能一个相对一个绝对（`-o .`），比之前先摆成同一种形状。
std::string inputKey(const std::filesystem::path& p) {
  std::error_code ec;
  auto abs = fs::absolute(p, ec);
  return toLowerAscii((ec ? p : abs).lexically_normal().generic_string());
}
} // namespace

void NameRegistry::reserveInput(const std::filesystem::path& input) {
  inputs_.insert(inputKey(input));
}

bool NameRegistry::isInput(const std::filesystem::path& path) const {
  return inputs_.count(inputKey(path)) != 0;
}

ItemPlan planItem(const Options& options, const std::filesystem::path& outDir,
                  const InputEntry& entry, const std::optional<SourceInfo>& source,
                  NameRegistry& names) {
  ItemPlan plan;
  const auto ext = entry.path.extension().string();

  if (isDrmExtension(ext)) {
    // §5：不尝试解析。交给 ffmpeg 只会换来一句 "Invalid data found"，
    // 而用户需要知道的是"这文件有 DRM"。
    plan.action = ItemAction::Fail;
    plan.errorCode = ErrorCode::DrmProtected;
    plan.errorMessage = "加密容器（" + ext + "），不支持转换";
    return plan;
  }

  // —— 先定"做什么"，因为它决定输出扩展名，而扩展名决定重名判断 ——
  bool copyOnly = false;
  std::string copyReason;
  if (source && source->lossy && options.format == Format::Flac) {
    // §1：「源本身是有损格式时，不默认转 FLAC——无损包装有损内容没有意义」。
    // 这里取"直接复制"那一支：用户要的是把这批歌搬过去，把一个 128k 的 mp3
    // 膨胀成五倍大的 FLAC 既骗人又占地方。要转 MP3 的话显式写 `-f mp3`。
    copyOnly = true;
    copyReason = "lossy_source";
  } else if (source && canCopyInsteadOfEncode(options, *source)) {
    copyOnly = true;
    copyReason = "same_format";
  }

  const std::string outExt = copyOnly ? ext : std::string(extensionFor(options.format));

  // —— 再定"去哪儿" ——
  fs::path relativeDir;
  if (options.structure == Structure::ArtistAlbum) {
    // 标签缺失不让文件失败：丢进"未知"目录，用户一眼就能看出哪些要补标签。
    const std::string artist =
        source && !source->artist.empty() ? source->artist : std::string("未知艺术家");
    const std::string album =
        source && !source->album.empty() ? source->album : std::string("未知专辑");
    relativeDir = fs::path(sanitizeComponent(artist)) / sanitizeComponent(album);
  }
  // flat（默认）下只保留文件名，撞名交给 NameRegistry。
  const auto stem = entry.path.stem().string();
  plan.output = names.take(outDir / relativeDir / (stem + outExt));
  plan.outputRelative = toSlash(fs::path(relativeDir) / (plan.output.filename()));

  // 输出正好是输入自己（`-o` 指到了源目录），或者是这一批里的另一个输入
  // （a.flac → a.mp3，而 a.mp3 也在输入里）。覆盖它等于毁掉源文件。
  std::error_code ec;
  if ((fs::equivalent(plan.output, entry.path, ec) && !ec) || names.isInput(plan.output)) {
    plan.action = ItemAction::Skip;
    plan.skipReason = "same_file";
    return plan;
  }

  if (fs::exists(util::win32Extended(plan.output), ec) && !ec &&
      options.existing == ExistingPolicy::Skip) {
    // §5「目标已存在默认跳过，可安全中断后重跑」。探存在走长路径形式：
    // 超 MAX_PATH 的目标探不到的话，跳过会变成"悄悄重新转码一遍"。
    plan.action = ItemAction::Skip;
    plan.skipReason = "target_exists";
    return plan;
  }

  plan.action = copyOnly ? ItemAction::Copy : ItemAction::Encode;
  plan.skipReason = copyReason; // Copy 时拿来当 `done` 事件的附注
  return plan;
}

} // namespace yinxia::transcode
