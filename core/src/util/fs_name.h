// 文件名 / 目录名的净化与去重。转码的输出目录（§6.6 的 artist-album 结构）和
// 下载的落盘路径（§6.5）要按同一套规则生成——两边各写一份的话，同一张专辑
// 下载来和转码出去会落到两个不同的目录里。
#pragma once

#include <cstddef>
#include <filesystem>
#include <string>
#include <string_view>

namespace yinxia::util {

/// 单个路径组件的字节上限。
///
/// 真正的硬限制是文件系统给的：ext4 是 **255 字节**，NTFS 是 255 个 UTF-16
/// 码元。取字节数更严的那个，并且留出余量——调用方拿到结果之后还要接
/// `"." + format`（§6.5 / §6.6）、`uniquePath` 还可能再加一个 ` (9999)`，
/// 加起来约 12 字节。
///
/// 一个中文字在 UTF-8 下占三字节，200 字节仍然能放下 66 个汉字；真被截断的
/// 多半是把整段简介塞进了标题字段的那种文件。
///
/// **这管不了整条路径的长度**：Windows 在没开长路径的情况下整条路径限 260
/// 字符，而 `<根>/<艺术家>/<专辑>/<标题>.flac` 四段加起来很容易超过。那是
/// 调用方选根目录时要考虑的事，单个组件的净化函数管不着。
inline constexpr std::size_t kMaxComponentBytes = 200;

/// 把一段文本变成**单个**合法的路径组件。
///
/// 统一按 Windows 的规则来（保留字符最多、还有 CON/NUL 这类保留名），即使在
/// Linux 上也一样——否则同一个库在两边产出的路径不一致，同步（§6.7）回来就
/// 对不上了。
///
/// 超过 [kMaxComponentBytes] 的会被截断，截断点保证落在 UTF-8 字符边界上
/// （截在半个汉字中间会产出非法 UTF-8，之后进库、进 JSON 都是麻烦）。
///
/// 结果保证非空：全是非法字符或空白时返回 `"_"`。
std::string sanitizeComponent(std::string_view text);

/// 给一个已经存在的路径找个不冲突的名字：`a.mp3` → `a (2).mp3` → `a (3).mp3`。
///
/// 序号加在**扩展名之前**，这样文件管理器和播放器仍然认得出格式。
/// [path] 不存在时原样返回。
///
/// 这里有一个无法消除的 TOCTOU：返回之后、真正创建之前，别的进程可能抢先
/// 建出同名文件。下载器用它选临时文件的最终去向，而最后一步是
/// `rename`——真撞上了会失败并把任务标成 io_error，不会悄悄覆盖掉别人的文件。
std::filesystem::path uniquePath(const std::filesystem::path& path);

} // namespace yinxia::util
