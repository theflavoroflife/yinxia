#pragma once
#include <cstdint>
#include <filesystem>
#include <functional>
#include <string>
#include <string_view>
#include <vector>

namespace yinxia::scan {

// design.md §6.1 流水线第一段：递归枚举某个根目录下的候选音频文件。
// 这一层只做"哪些文件值得往下走"的判断，不碰数据库、不读标签。

struct WalkOptions {
  // 符号链接默认不跟随（防环）。design.md §6.1 说可由设置项打开。
  bool followSymlinks = false;
  // 小于这个字节数的文件直接跳过（§6.1 的 "<1 KB 文件"）。
  int64_t minFileSize = 1024;
};

struct FileEntry {
  std::string relativePath; // 相对 root，分隔符统一成 '/'
  int64_t size = 0;
  int64_t mtime = 0;        // unix 秒
};

struct WalkResult {
  std::vector<FileEntry> files;
  int64_t skippedEncrypted = 0; // .ncm/.qmc* 这类加密容器，扫描结束提示一次
  int64_t skippedSmall = 0;     // 小于 minFileSize
  int64_t skippedOther = 0;     // 非白名单后缀
  bool cancelled = false;       // 被 cancelled() 中断，files 里是已枚举的部分
};

// 白名单：§6.1 列出的 13 种扩展名。ext 带不带前导 '.' 都认，大小写不敏感。
bool isAudioExtension(std::string_view ext);

// 加密容器：.mflac / .mgg / .qmc* / .ncm。命中只计数，不读取文件内容。
bool isEncryptedExtension(std::string_view ext);

// 枚举 root 下的所有候选文件。
//   - cancelled 每处理一个条目检查一次；返回 true 就停下，已枚举的部分保留
//     （§6.1 "取消后已完成部分保留，下次继续"）；
//   - 目录名以 '.' 开头、或命中系统/回收站目录名单的，整棵子树跳过；
//   - root 不存在或不是目录时抛 std::runtime_error（前缀 io_error:）。
// 遍历是深度优先的：同一目录内先按文件名字典序吐出文件，再依次下钻子目录。
// 顺序确定，结果可测，同一目录下的文件也会挨在一起（后面 diff 按目录分批要用）。
WalkResult walk(const std::filesystem::path& root,
                const WalkOptions& options = {},
                const std::function<bool()>& cancelled = {});

// 把 walk 出来的相对路径还原成可以直接打开的绝对路径。Windows 上会带上 "\\?\"
// 前缀（§6.1 长路径），所以后面 TagLib/fstream 打开超过 260 字符的路径不会失败。
// 库里存的始终是相对路径，绝对路径只在要真正碰文件时临时拼出来。
std::filesystem::path resolvePath(const std::filesystem::path& root,
                                  std::string_view relativePath);

} // namespace yinxia::scan
