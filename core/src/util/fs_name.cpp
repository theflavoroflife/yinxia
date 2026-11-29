#include "util/fs_name.h"

#include <array>
#include <system_error>

#include "util/paths.h"

namespace fs = std::filesystem;

namespace yinxia::util {

namespace {

/// 把结尾的点和空格、开头的空格去掉。Windows 下这两种名字能创建，但之后
/// 打不开也删不掉——资源管理器会把它们规整掉，于是拿着原名去 open 就找不着。
/// 截断之后要再跑一遍（砍完正好露出一个点），所以单独拎出来。
void trimEdges(std::string& out) {
  while (!out.empty() && (out.back() == '.' || out.back() == ' ')) out.pop_back();
  while (!out.empty() && out.front() == ' ') out.erase(out.begin());
}

char asciiUpper(char c) {
  return (c >= 'a' && c <= 'z') ? static_cast<char>(c - 'a' + 'A') : c;
}

bool equalsIgnoreAsciiCase(std::string_view a, std::string_view b) {
  if (a.size() != b.size()) return false;
  for (size_t i = 0; i < a.size(); ++i) {
    if (asciiUpper(a[i]) != asciiUpper(b[i])) return false;
  }
  return true;
}

/// DOS 时代留下来的设备名。在 Windows 上这些名字**任何目录里都不能用**：
/// `CON` 是控制台、`NUL` 是空设备，`fopen("CON", "w")` 会写到控制台而不是
/// 建出文件，`LPT1` 更是直接去找并口。
///
/// 两个容易漏的细节：
///   - 扩展名不解围——`CON.mp3` 和 `CON` 一样是设备（Windows 只看第一个点
///     之前的部分），所以比较也只看那一截；
///   - 尾随空格会被忽略，`"CON "` 同样是设备名（开头的空格不会，`" CON"`
///     是个正常文件名）。
///
/// 返回该在哪儿插一个 `_` 把它变成普通名字；不是设备名时返回 `npos`。
/// 插在设备名那一截的**末尾**而不是整串的末尾：标题叫 `Con.Man` 时
/// `Con_.Man` 比 `Con.Man_` 像话得多（后者等于把扩展名也改了）。
size_t reservedDeviceFixup(std::string_view name) {
  std::string_view base = name.substr(0, name.find('.'));
  while (!base.empty() && base.back() == ' ') base.remove_suffix(1);

  bool reserved = false;
  static constexpr std::array<std::string_view, 4> kDevices{"CON", "PRN", "AUX", "NUL"};
  for (auto device : kDevices) {
    if (equalsIgnoreAsciiCase(base, device)) reserved = true;
  }
  // COM0–COM9 / LPT0–LPT9。
  if (base.size() == 4 && base[3] >= '0' && base[3] <= '9') {
    const auto prefix = base.substr(0, 3);
    if (equalsIgnoreAsciiCase(prefix, "COM") || equalsIgnoreAsciiCase(prefix, "LPT")) {
      reserved = true;
    }
  }
  return reserved ? base.size() : std::string_view::npos;
}

} // namespace

std::string sanitizeComponent(std::string_view text) {
  std::string out;
  out.reserve(text.size());
  for (unsigned char c : text) {
    // Windows 的保留字符。Linux/macOS 上只有 `/` 非法，但统一处理才能保证
    // 同一个库在两边产出同样的目录名——否则同步回来的路径对不上。
    if (c < 0x20 || c == '<' || c == '>' || c == ':' || c == '"' || c == '/' || c == '\\' ||
        c == '|' || c == '?' || c == '*') {
      out += '_';
      continue;
    }
    out += static_cast<char>(c);
  }
  trimEdges(out);

  if (out.size() > kMaxComponentBytes) {
    // 截断点要落在字符边界上：UTF-8 的续字节高两位恒为 `10`，撞上就往回退。
    // 一刀切在半个汉字中间产出的是非法 UTF-8，`tracks.path` 存进去之后
    // JSON 序列化（§4.1）和 UI 显示都会出问题，比名字长更难查。
    size_t cut = kMaxComponentBytes;
    while (cut > 0 && (static_cast<unsigned char>(out[cut]) & 0xC0) == 0x80) --cut;
    out.resize(cut);
    trimEdges(out); // 砍完可能正好露出一个尾点
  }

  if (out.empty()) return "_";
  // 加一个 `_` 而不是整个换掉：用户还认得出这是哪首歌。放在最后做，因为
  // 截断之后才知道最终的名字是什么（`"CONcerto…"` 砍短了也可能变成 `"CON"`）。
  const size_t fixup = reservedDeviceFixup(out);
  if (fixup != std::string_view::npos) out.insert(fixup, 1, '_');
  return out;
}

fs::path uniquePath(const fs::path& path) {
  // exists 要走长路径形式（util/paths）：超过 MAX_PATH 的路径上，未加前缀的
  // exists 会把"打不开"当成"不存在"，返回原名，随后 rename 撞上真存在的文件，
  // 复制兜底又是 overwrite_existing——等于把别人的文件悄悄覆盖掉。
  std::error_code ec;
  if (!fs::exists(win32Extended(path), ec)) return path;

  const fs::path dir = path.parent_path();
  const std::string stem = path.stem().string();
  const std::string ext = path.extension().string();

  // 上限纯粹是防呆：真有人在一个目录里堆了上千个同名文件，与其无限循环下去
  // 不如把最后一次的结果交出去让 rename 报错。
  for (int n = 2; n < 10000; ++n) {
    fs::path candidate = dir / (stem + " (" + std::to_string(n) + ")" + ext);
    if (!fs::exists(win32Extended(candidate), ec)) return candidate;
  }
  return path;
}

} // namespace yinxia::util
