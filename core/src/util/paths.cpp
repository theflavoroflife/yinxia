#include "util/paths.h"

#include <algorithm>
#include <utility>

#ifdef _WIN32

#include <windows.h>

namespace fs = std::filesystem;

namespace yinxia::util {

namespace {

/// 设备命名空间（`\\?\` / `\\.\`）原样透传的判定。
bool isDeviceNamespace(const std::wstring& raw) {
  return raw.rfind(L"\\\\?\\", 0) == 0 || raw.rfind(L"\\\\.\\", 0) == 0;
}

/// 盘符路径的前缀形式：先 lexically_normal + make_preferred——内核对带前缀
/// 的路径不做任何规范化，正斜杠、`.`、`..` 都会原样进内核。
fs::path prefixDrive(const fs::path& p) {
  fs::path normalized = p.lexically_normal();
  normalized.make_preferred();
  return fs::path(L"\\\\?\\" + normalized.native());
}

/// UNC 的前缀形式：`\\server\share\...` → `\\?\UNC\server\share\...`。
/// 不走 lexically_normal：libstdc++ 对 UNC 的分解会把 root 的 `\\` 吃掉一个
/// （`\\srv` 变 `\srv`），规整反而把路径改坏；只换正斜杠。点段（`.` / `..`）
/// 也不做——真有人在 UNC 里写 `..`，加前缀之前它也一样打不开。
fs::path prefixUnc(const std::wstring& raw) {
  std::wstring s = raw;
  std::replace(s.begin(), s.end(), L'/', L'\\');
  return fs::path(L"\\\\?\\UNC\\" + s.substr(2));
}

/// 把绝对路径无条件升级成前缀形式（不看长度），相对路径和设备命名空间原样
/// 返回。给 listDirectory 内部用：一个自身 ≤260 的目录也会装着 >260 的孩子，
/// 枚举如果按长度决定加不加前缀，超长的那个孩子会从结果里消失。
fs::path win32AlwaysExtended(const fs::path& p) {
  if (p.empty()) return p;

  const std::wstring raw = p.native();
  if (isDeviceNamespace(raw)) return p;

  const bool unc = raw.rfind(L"\\\\", 0) == 0;
  if (!unc && p.is_relative()) return p; // `\\?\` 只收绝对路径

  return unc ? prefixUnc(raw) : prefixDrive(p);
}

} // namespace

fs::path win32Extended(const fs::path& p) {
  if (p.empty()) return p;

  const std::wstring raw = p.native();
  if (isDeviceNamespace(raw)) return p;

  // libstdc++ 在 Windows 上把 `\\srv\share\...` 这类 UNC 解析成"空 root_name +
  // root_directory"，于是 is_relative() 对它返回 true（对 `\\?\` / `\\.\` 同样）。
  // 所以相对性判断只对盘符路径做；native 以 `\\` 开头的一律按 UNC 对待——
  // Win32 也是这么认的。
  const bool unc = raw.rfind(L"\\\\", 0) == 0;
  if (!unc && p.is_relative()) return p;

  // 长度按 UTF-16 码元数——native() 在 Windows 上就是 wstring，size() 天然是
  // 这个口径，也正是 MAX_PATH 的计法。判断放在任何规整之前：入参的字面长度
  // 已经能说明问题。
  if (raw.size() <= kLongPathThreshold) return p;

  return unc ? prefixUnc(raw) : prefixDrive(p);
}

std::vector<DirEntry> listDirectory(const fs::path& dir, std::error_code& ec) {
  ec.clear();
  std::vector<DirEntry> out;

  const fs::path ext = win32AlwaysExtended(dir);
  std::wstring pattern = ext.native();
  if (!pattern.empty() && pattern.back() != L'\\') pattern.push_back(L'\\');
  pattern.push_back(L'*');

  WIN32_FIND_DATAW fd;
  const HANDLE h = FindFirstFileW(pattern.c_str(), &fd);
  if (h == INVALID_HANDLE_VALUE) {
    ec = std::error_code(static_cast<int>(GetLastError()), std::system_category());
    return out;
  }

  do {
    // FindFirstFileW 会把 `.` 和 `..` 原样吐出来（fs::directory_iterator 不）。
    // 调用方拿到 `..` 去做"目录 / 名字"会拼出父目录——按目录处理就是灾难
    // （往上一层递归），这里必须拦掉。
    const std::wstring name(fd.cFileName);
    if (name == L"." || name == L"..") continue;
    // 只有"名字代理"类的重解析点（符号链接、目录联接）才算链接。OneDrive
    // 按需文件的占位符、去重文件也挂着 REPARSE_POINT 属性，但它们就是普通
    // 文件/目录——当链接跳过的话，放在 OneDrive 里的音乐库会扫出 0 首。
    // dwReserved0 只在带 REPARSE_POINT 属性时才是重解析标签。
    const bool reparse = (fd.dwFileAttributes & FILE_ATTRIBUTE_REPARSE_POINT) != 0;
    out.push_back({fs::path(name),
                   (fd.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY) != 0,
                   reparse && IsReparseTagNameSurrogate(fd.dwReserved0)});
  } while (FindNextFileW(h, &fd));

  // 循环正常结束的标志是 ERROR_NO_MORE_FILES；别的都是"枚举半路断了"。
  const DWORD last = GetLastError();
  FindClose(h);
  if (last != ERROR_NO_MORE_FILES) {
    ec = std::error_code(static_cast<int>(last), std::system_category());
  }
  return out;
}

bool createDirs(const fs::path& dir, std::error_code& ec) {
  ec.clear();
  const fs::path ext = win32Extended(dir);
  if (ext == dir) return fs::create_directories(dir, ec);

  // 前缀形式：fs::create_directories 对它死循环（libstdc++ 按 parent_path
  // 递归，前缀形式的分解不收敛），改成按反斜杠边界逐层 create_directory。
  // 先算"根"到哪儿为止——`\\?\C:` 或 `\\?\UNC\server\share`——根这一段不
  // mkdir（盘符/共享本身要么本来就在，要么 create_directory 也建不出来）。
  const std::wstring& s = ext.native();
  size_t rootEnd;
  if (s.rfind(L"\\\\?\\UNC\\", 0) == 0) {
    const size_t p1 = s.find(L'\\', 8);
    const size_t p2 = p1 == std::wstring::npos ? std::wstring::npos
                                               : s.find(L'\\', p1 + 1);
    rootEnd = p2 == std::wstring::npos ? s.size() : p2 + 1;
  } else {
    const size_t p1 = s.find(L'\\', 6);
    rootEnd = p1 == std::wstring::npos ? s.size() : p1 + 1;
  }

  bool any = false;
  size_t pos = rootEnd;
  while (pos < s.size()) {
    size_t next = s.find(L'\\', pos);
    if (next == std::wstring::npos) next = s.size();
    if (next > pos) {
      fs::path layer(s.substr(0, next));
      std::error_code mkEc;
      if (fs::create_directory(layer, mkEc)) {
        any = true;
      } else if (mkEc) {
        // 失败但目录其实在了（权限探不到的共享、并发先建）不算错误，
        // 与 create_directories 的语义一致。
        std::error_code exEc;
        if (!fs::exists(layer, exEc)) {
          ec = mkEc;
          return false;
        }
      }
    }
    pos = next + 1;
  }
  return any;
}

} // namespace yinxia::util

#else // !_WIN32

namespace fs = std::filesystem;

namespace yinxia::util {

fs::path win32Extended(const fs::path& p) { return p; }

std::vector<DirEntry> listDirectory(const fs::path& dir, std::error_code& ec) {
  ec.clear();
  std::vector<DirEntry> out;
  // 这里没有 MinGW 那个坑，标准接口就够。
  for (fs::directory_iterator it(dir, fs::directory_options::skip_permission_denied, ec);
       !ec && it != fs::directory_iterator(); it.increment(ec)) {
    std::error_code linkEc;
    std::error_code typeEc;
    out.push_back({it->path().filename(),
                   it->is_directory(typeEc) && !typeEc,
                   it->is_symlink(linkEc) && !linkEc});
  }
  return out;
}

bool createDirs(const fs::path& dir, std::error_code& ec) {
  return fs::create_directories(dir, ec);
}

} // namespace yinxia::util

#endif
