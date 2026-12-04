#include "walker.h"

#include <algorithm>
#include <array>
#include <cctype>
#include <chrono>
#include <stdexcept>
#include <system_error>
#include <utility>

#include "util/paths.h"

namespace fs = std::filesystem;

namespace yinxia::scan {
namespace {

std::string toLower(std::string_view s) {
  std::string out;
  out.reserve(s.size());
  for (char c : s) {
    out.push_back(static_cast<char>(std::tolower(static_cast<unsigned char>(c))));
  }
  return out;
}

// 统一成"不带点的小写后缀"，调用方传 ".MP3" / "mp3" / "MP3" 都一样。
std::string normalizeExt(std::string_view ext) {
  if (!ext.empty() && ext.front() == '.') ext.remove_prefix(1);
  return toLower(ext);
}

constexpr std::array<std::string_view, 16> kAudioExts = {
    "mp3", "flac", "wav", "m4a", "aac", "ogg", "opus",
    "wma", "ape",  "aiff", "aif", "wv", "tta",
    "mp1", "mp2",  "dsf",
};

// 整棵子树跳过的目录名（大小写不敏感）。以 '.' 开头的目录单独判，不列在这里。
constexpr std::array<std::string_view, 5> kSkipDirs = {
    "$recycle.bin", "recycler", "system volume information", "__macosx", "lost+found",
};

bool startsWith(const std::string& s, std::string_view prefix) {
  return s.size() >= prefix.size() && s.compare(0, prefix.size(), prefix) == 0;
}

bool shouldSkipDir(const std::string& name) {
  if (name.empty()) return true;
  // 隐藏目录（含 .git/.cache/.Trash 这类）一律不进。
  if (name.front() == '.') return true;
  auto lower = toLower(name);
  for (auto skip : kSkipDirs) {
    if (lower == skip) return true;
  }
  return false;
}

// Windows 上 MAX_PATH(260) 的限制要靠 "\\?\" 前缀绕开（design.md §6.1）。
// 前缀只接受完全限定、已规范化、用反斜杠的路径，所以先 absolute + normalize。
// 非 Windows 平台原样返回。
fs::path longPath(const fs::path& p) {
#ifdef _WIN32
  auto native = p.native();
  if (native.rfind(L"\\\\?\\", 0) == 0 || native.rfind(L"\\\\.\\", 0) == 0) return p;
  std::error_code ec;
  auto abs = fs::absolute(p, ec);
  if (ec) return p;
  abs = abs.lexically_normal();
  auto s = abs.native();
  // UNC 路径（\\server\share）要写成 \\?\UNC\server\share。
  if (s.rfind(L"\\\\", 0) == 0) return fs::path(L"\\\\?\\UNC" + s.substr(1));
  return fs::path(L"\\\\?\\" + s);
#else
  return p;
#endif
}

} // namespace

int64_t toUnixSeconds(fs::file_time_type t) {
  using namespace std::chrono;
  return duration_cast<seconds>(fs::file_time_type::clock::to_sys(t).time_since_epoch()).count();
}

std::filesystem::path resolvePath(const fs::path& root, std::string_view relativePath) {
  std::string rel(relativePath);
#ifdef _WIN32
  // "\\?\" 前缀的路径不会被 Win32 做正斜杠翻译，必须全部换成反斜杠，
  // 否则 \\?\C:\music/sub/a.mp3 会直接打不开。
  std::replace(rel.begin(), rel.end(), '/', '\\');
#endif
  return longPath(root) / fs::path(rel);
}

bool isAudioExtension(std::string_view ext) {
  auto e = normalizeExt(ext);
  for (auto known : kAudioExts) {
    if (e == known) return true;
  }
  return false;
}

std::vector<std::string_view> audioExtensions() {
  return {kAudioExts.begin(), kAudioExts.end()};
}

bool isEncryptedExtension(std::string_view ext) {
  auto e = normalizeExt(ext);
  if (e == "ncm") return true;
  // qmc0/qmc3/qmcflac/qmcogg… 以及野生的 mflac0/mgg1，统一按前缀认，
  // 省得每出一个新变种就回来改一次名单。
  return startsWith(e, "qmc") || startsWith(e, "mflac") || startsWith(e, "mgg");
}

WalkResult walk(const fs::path& root,
                const WalkOptions& options,
                const std::function<bool()>& cancelled) {
  std::error_code ec;
  if (!fs::is_directory(root, ec) || ec) {
    throw std::runtime_error("io_error: not a directory: " + root.string());
  }

  WalkResult result;
  auto base = longPath(root);

  // 显式栈而不是 recursive_directory_iterator：一是要按目录名排序保证结果稳定，
  // 二是命中跳过名单时要整棵子树丢掉，三是相对路径自己拼比每次 lexically_relative
  // 便宜。pending 里存 (绝对路径, 相对前缀)，相对前缀已经带好尾部 '/'。
  std::vector<std::pair<fs::path, std::string>> pending;
  pending.emplace_back(base, std::string());

  while (!pending.empty()) {
    if (cancelled && cancelled()) {
      result.cancelled = true;
      break;
    }
    auto [dir, prefix] = std::move(pending.back());
    pending.pop_back();

    std::vector<util::DirEntry> entries;
    std::error_code iterEc;
    // 枚举走 util::listDirectory（FindFirstFileW）：fs::directory_iterator 在
    // 前缀路径超过 ~260 码元时会**静默枚举当前工作目录**（见 util/paths.h），
    // 深层目录树会整棵扫歪，这里必须绕开它。
    entries = util::listDirectory(dir, iterEc);
    // 读不动的目录（权限、设备掉线）跳过就是了，不要让整次扫描失败——但要
    // 记下来：这棵子树里的曲目不是"没了"，只是这次没看到。枚举半路断掉的
    // 情况 entries 里还有已经读到的那部分，照用。
    if (iterEc) {
      result.incomplete = true;
      if (entries.empty()) continue;
    }

    std::sort(entries.begin(), entries.end(),
              [](const util::DirEntry& a, const util::DirEntry& b) {
                return a.name.native() < b.name.native();
              });

    // 栈是后进先出，想让遍历顺序接近字典序就倒着压。
    std::vector<std::pair<fs::path, std::string>> subdirs;

    for (const auto& entry : entries) {
      if (cancelled && cancelled()) {
        result.cancelled = true;
        break;
      }
      auto name = entry.name.string();
      if (name.empty()) continue;

      // 重解析点（符号链接 + junction）不跟就不进，跟了也可能绕进环——
      // 跟随语义由 options.followSymlinks 决定。
      if (entry.isSymlink && !options.followSymlinks) continue;
      const fs::path entryPath = dir / entry.name;

      if (entry.isDirectory) {
        if (!shouldSkipDir(name)) {
          subdirs.emplace_back(entryPath, prefix + name + "/");
        }
        continue;
      }

      // "._foo.mp3" 这类 macOS 资源分叉、以及各种隐藏临时文件，不当候选。
      if (name.front() == '.') continue;

      auto ext = entry.name.extension().string();
      if (!isAudioExtension(ext)) {
        if (isEncryptedExtension(ext)) {
          ++result.skippedEncrypted;
        } else {
          ++result.skippedOther;
        }
        continue;
      }

      std::error_code sizeEc;
      auto size = static_cast<int64_t>(fs::file_size(entryPath, sizeEc));
      if (sizeEc) {
        result.incomplete = true; // 文件在，只是这次探不到；别当它被删了
        continue;
      }
      if (size < options.minFileSize) {
        ++result.skippedSmall;
        continue;
      }

      std::error_code timeEc;
      auto mtime = fs::last_write_time(entryPath, timeEc);

      FileEntry file;
      file.relativePath = prefix + name;
      file.size = size;
      file.mtime = timeEc ? 0 : toUnixSeconds(mtime);
      result.files.push_back(std::move(file));
    }

    if (result.cancelled) break;
    for (auto it = subdirs.rbegin(); it != subdirs.rend(); ++it) {
      pending.push_back(std::move(*it));
    }
  }

  return result;
}

} // namespace yinxia::scan
