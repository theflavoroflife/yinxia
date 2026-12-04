/* core/src/util/paths.h
 * 路径的跨平台落地辅助。目前两件事：Windows 的扩展长路径前缀，以及一条
 * 靠得住的目录枚举。
 *
 * 为什么需要前缀：Windows 不开系统级长路径支持（注册表 LongPathsEnabled）时，
 * 文件 API 的整条路径限 260 个 UTF-16 码元（MAX_PATH）。而下载的落盘路径是
 * `<dataDir>/downloads/<艺术家>/<专辑>/<标题>.flac` 四段（§6.5），封面缓存还有
 * 一层 hash 分桶——dataDir 本身长一点（中文用户名下的 AppData 很常见）就会超。
 * fs_name（§14.8）管的是**单个组件**的长度，管不了整条；整条就得靠这里。
 *
 * 为什么需要自己的目录枚举：libstdc++（MinGW）的 fs::directory_iterator 在
 * Windows 上对超过约 260 个 UTF-16 码元的前缀路径**不报错也不失败，而是静默
 * 枚举当前工作目录的条目**（实测 GCC 15 / MinGW-w64：路径 ≤232 正常，≥293
 * 全错，ec 还报"操作成功"；原生 FindFirstFileW 带同样的前缀到 415 都完全
 * 正常）。扫描深层库目录时这不是"看不见文件"，是"把 cwd 的文件当目录内容"
 * ——必须绕开它。
 *
 * 用法约定：前缀形式**只拿去喂文件系统调用**（ofstream / fs::rename /
 * TagLib 的 FileRef），不落库、不进错误消息、不回传给 Dart——库和 UI 里存的
 * 永远是普通形式，前缀是每次进 syscall 时现场算的。这样 `tracks.path` 在
 * 系统后来开了长路径支持之后也不用迁移。
 */
#ifndef YINXIA_UTIL_PATHS_H
#define YINXIA_UTIL_PATHS_H

#include <cstddef>
#include <filesystem>
#include <string>
#include <string_view>
#include <system_error>
#include <vector>

namespace yinxia::util {

/// 曲库、配置及 FFI 中的路径使用 UTF-8，Windows 文件 API 使用原生宽字符。
inline std::filesystem::path pathFromUtf8(std::string_view text) {
  return std::filesystem::path(std::u8string(text.begin(), text.end()));
}

inline std::string pathToUtf8(const std::filesystem::path& path) {
  const auto text = path.u8string();
  return std::string(text.begin(), text.end());
}

/// 超过这个长度（Windows 上按 UTF-16 码元计，正是 MAX_PATH 的口径）就把
/// 绝对路径升级成 `\\?\` 扩展形式。260 里留出 20 的余量，是因为调用方往往
/// 还要在同目录拼临时文件名：`.part`、` (2)`、`.tmp<counter>`。
inline constexpr std::size_t kLongPathThreshold = 240;

/// 把 [p] 变成可以直接交给 Windows 文件 API 的形式：
///
/// - 相对路径原样返回（`\\?\` 只接受绝对路径，这一层不做 absolute()——
///   语义上它该由调用方决定基准目录）；
/// - 未超长的路径原样返回——给短路径加前缀没有收益，还会失去内核的
///   路径规范化（`..`、大小写规整），换来的只有风险；
/// - 超长的盘符路径加 `\\?\` 前缀，超长的 UNC（`\\server\share\...`）改写成
///   `\\?\UNC\server\share\...`；
/// - 已带 `\\?\` / `\\.\` 前缀的（设备命名空间）原样透传。
///
/// 加前缀之前会先 `lexically_normal()` + `make_preferred()`：内核对带前缀的
/// 路径**不做任何规范化**，正斜杠、`.`、`..` 都会原样进内核。所以这个分支
/// 的返回值可能与入参不等（返回的是规整后的形式）。UNC 是例外——只换正斜杠，
/// 不做点段规整（理由见实现）。
///
/// 单文件操作（open / stat / rename / remove / copy_file）在前缀形式上是
/// 好的，**任何长度都行**；坏的只有会自己递归或枚举的那几个 fs 接口
/// （create_directories / remove_all / directory_iterator），它们分别由这里的
/// [createDirs] 和 [listDirectory] 顶上。
///
/// 非 Windows 平台恒等返回。
std::filesystem::path win32Extended(const std::filesystem::path& p);

/// 一次目录枚举（非递归，单层）得到的一条条目。
struct DirEntry {
  /// 纯文件名，不含目录部分、不带长路径前缀——拼完整路径用
  /// `dir / entry.name`，得到的自然是普通形式。
  std::filesystem::path name;

  /// 目录属性。指到目录的符号链接也为 true（和 fs::directory_entry 一致）。
  bool isDirectory = false;

  /// 符号链接。Windows 上按重解析点判定，因此 junction / mount point 也算
  /// ——对扫描器来说这更安全：跟着 junction 走可能绕进环。
  bool isSymlink = false;
};

/// 枚举 [dir] 的一层内容，跳过 `.` 和 `..`。返回顺序是系统给的顺序
/// （Windows 上按 NTFS 的 B+ 树序），**要稳定序请调用方自己 sort**。
///
/// 失败（目录不存在、无权限）写 [ec]；失败前已经拿到的条目仍然返回——
/// 枚举到一半断掉时，前一半是有价值的，调用方（walk）可以自己决定收不收。
///
/// Windows 上直接走 FindFirstFileW（路径先升级成扩展长路径形式，见文件头）；
/// 其他平台用 fs::directory_iterator——那边没有这个坑。
std::vector<DirEntry> listDirectory(const std::filesystem::path& dir,
                                    std::error_code& ec);

/// 建目录树（含所有父目录），语义对齐 `fs::create_directories`：返回"这次
/// 是否真的建了东西"，失败写进 [ec]。
///
/// 为什么不直接 `fs::create_directories(win32Extended(p))`：libstdc++（MinGW）
/// 的实现对前缀路径会**死循环**——它按 parent_path 递归，而前缀形式在它的
/// 分解下不收敛。超长时这里改成逐层手动 `create_directory`；单层的
/// create_directory 在前缀形式上是好的（同上，坏的只有会自己递归的那两个）。
///
/// 调用方传**普通形式**的目录，前缀由这里处理。非 Windows 平台等价于
/// `fs::create_directories`。
bool createDirs(const std::filesystem::path& dir, std::error_code& ec);

} // namespace yinxia::util

#endif /* YINXIA_UTIL_PATHS_H */
