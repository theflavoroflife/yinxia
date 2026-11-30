// 把一次转换翻译成一条 ffmpeg 命令行（transcode.md §1）。
//
// 这里只做**纯粹的参数拼装**：给定选项、源文件信息和输入/输出路径，产出一个
// argv。不碰文件系统、不起进程。这么切分有两个实际好处：
//   1. `--dry-run` 要打印"将要执行什么"，和真跑时用的必须是同一份逻辑，
//      否则 dry-run 就成了安慰剂；
//   2. 这一层的 bug（少一个 `-map`、位深写错）是整批文件一起错的，必须能在
//      没有 ffmpeg 的机器上用单测钉死。
#pragma once

#include <optional>
#include <string>
#include <vector>

#include "options.h"

namespace yinxia::transcode {

/// 源文件里和编码决策相关的那几项。由 ffprobe（或扫描库里已有的记录）填。
///
/// 字段都带"未知"状态（0 / 空串）：探测失败不该让整个文件失败，退回到
/// "原样交给 ffmpeg 自己决定"通常是对的。
struct SourceInfo {
  /// 采样率，Hz。0 = 未知。决定是否需要降到 48k（§1）。
  int sampleRate = 0;
  /// 位深。0 = 未知 / 有损格式没有这个概念。
  int bitsPerSample = 0;
  /// 源是否是有损格式。决定"不默认转 FLAC"那条规则（§1）。
  bool lossy = false;
  /// 是否带内嵌封面。没有封面时不能写 `-map 0:v`，否则 ffmpeg 直接报错。
  bool hasCover = false;
  /// 封面流的编码（`mjpeg` / `png` …，小写）。空 = 未知。walkman 预设靠它
  /// 判断要不要把封面转成 JPEG（Walkman 只认 JPEG 封面）。
  std::string coverCodec;
  /// 解码器名（`flac` / `mp3` / `aac` …），只用于日志和"已是目标格式"的判断。
  std::string codec;
  /// 艺术家 / 专辑标签。只有 `--structure artist-album` 用得上；取不到就
  /// 退回"未知艺术家"之类的占位，不让一个缺标签的文件整个失败。
  std::string artist;
  std::string album;
};

/// 最终用的采样率。`std::nullopt` = 保持原值（不往命令行里写 `-ar`）。
///
/// 规则（§1）：显式 `--sample-rate` 最大；否则输出是 MP3/AAC 且源高于 48 kHz
/// 时降到 48 kHz；FLAC 一律保持原值。
std::optional<int> resolveSampleRate(const Options& options, const SourceInfo& source);

/// 最终用的位深，只对 FLAC 有意义。`std::nullopt` = 保持原值。
std::optional<int> resolveBitDepth(const Options& options, const SourceInfo& source);

/// 源的编解码和目标格式是不是同一种。用于"已是目标格式"的判断（§5）。
bool codecMatchesFormat(const std::string& codec, Format format);

/// 这次转换能不能退化成直接复制（§5「已是目标格式且参数一致时直接复制」）。
///
/// 判断偏保守：任何"可能改变音频数据"的选项（重采样、改位深、FLAC 压缩级别
/// 不是默认值）都让它返回 false。复制错了听不出来，重编码错了也听不出来——
/// 但前者会让用户以为自己转过了。
bool canCopyInsteadOfEncode(const Options& options, const SourceInfo& source);

/// 拼出 ffmpeg 的参数表，**不含** ffmpeg 可执行文件本身（调用方自己放在 [0]）。
///
/// 之所以返回 `vector<string>` 而不是一条命令行字符串：路径里有空格和中文是
/// 常态，拼成字符串再让 shell 拆一遍是个必错的环节。进程启动走的是
/// CreateProcess/execv 那条路，不经过 shell。
std::vector<std::string> buildEncodeArgs(const Options& options, const SourceInfo& source,
                                         const std::string& input, const std::string& output);

/// 把 argv 拼成一条**仅供显示**的命令行（`--dry-run` 和日志用）。
/// 带空格的项会加引号。不保证能原样粘回 shell 里执行——它不是为那个设计的。
std::string formatCommand(const std::vector<std::string>& argv);

/// 找 ffmpeg。顺序：显式 `--ffmpeg` → 环境变量 `YINXIA_FFMPEG` → PATH。
/// 找不到返回空串，调用方应按 §2.3 返回退出码 4。
///
/// 显式给了路径就**不再回退**：用户指定了哪个 ffmpeg，却被悄悄换成 PATH 里
/// 另一个版本，是比"找不到"更难查的问题。
std::string findFfmpeg(const std::string& explicitPath);

} // namespace yinxia::transcode
