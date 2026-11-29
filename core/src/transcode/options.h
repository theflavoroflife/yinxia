// yinxia-convert 的参数模型与解析，契约见 docs/transcode.md §2。
//
// 放在 core/src/transcode/ 而不是 cli/，是因为**同一套选项有两个入口**：
// 命令行（argv）和 §4.2 的 `transcode.start`（JSON）。两边必须对同一组
// 预设、同一组默认值、同一组互斥规则给出同样的结果，否则"App 里转的"和
// "终端里转的"会悄悄不一样——而 transcode.md §4 的全部意义就是让这两条路
// 走同一份逻辑。cli/ 那边只剩 argv → parseArgs → 退出码的映射。
#pragma once

#include <optional>
#include <string>
#include <vector>

namespace yinxia::transcode {

/// 输出格式。只有这三种（transcode.md §1）：覆盖 99% 的用途，
/// 再多就是让用户面对一堆选项。OGG/Opus 只作为**输入**支持。
enum class Format { Flac, Mp3, Aac };

/// 有损输出的质量档。FLAC 用 flacLevel，不看这个字段。
enum class Quality { K320, K256, K192, Vbr0 };

/// 输出目录结构。
enum class Structure {
  /// 全部平铺到输出目录，重名时加 ` (2)` 后缀。
  Flat,
  /// `<艺术家>/<专辑>/` 两级。Walkman 这类设备靠目录结构做浏览。
  ArtistAlbum,
};

/// 目标文件已存在时怎么办。做成一个枚举而不是两个 bool，是因为
/// `overwrite=true, skipExisting=true` 是个无意义的状态，不该表示得出来。
enum class ExistingPolicy { Skip, Overwrite };

/// 参数预设（transcode.md §2.2）。预设只是一组选项的别名，
/// 显式选项**永远**压过预设，与它们在命令行上的先后无关。
enum class Preset { Standard, Walkman, Compat };

/// 一次转码任务的全部输入。所有字段都已经解析完毕、没有"未指定"状态——
/// 预设与默认值的填充在 parseArgs 里就做完了，下游不用再操心优先级。
struct Options {
  /// 输入路径，可以是文件或目录（目录递归）。至少一个。
  std::vector<std::string> inputs;

  /// 输出目录。空字符串表示按 transcode.md §2.1 从输入推导
  /// （`<输入目录同级>/<目录名>_<format>`），推导需要文件系统信息，
  /// 所以留给 job_runner 做，不在解析期完成。
  std::string outDir;

  Format format = Format::Flac;

  /// 只在 [format] 是 Mp3/Aac 时有意义。
  Quality quality = Quality::K320;

  /// FLAC 压缩级别 0–8。
  int flacLevel = 8;

  /// 重采样目标；nullopt = 保持原值。注意 transcode.md §1 还有一条**运行期**
  /// 规则：源 >48kHz 且输出有损时自动降到 48k，那条在 job_runner 里做，
  /// 因为解析期还不知道源的采样率。
  std::optional<int> sampleRate;

  /// FLAC 位深 16/24；nullopt = 保持原值。
  std::optional<int> bitDepth;

  Structure structure = Structure::Flat;
  ExistingPolicy existing = ExistingPolicy::Skip;

  /// 并行度，≥1。默认 CPU/2——转码是 CPU 密集的，占满核心会让机器没法用，
  /// 而这个工具的典型场景是"后台转一个专辑，同时继续干别的"。
  int jobs = 1;

  /// 只输出计划，不写文件。
  bool dryRun = false;

  /// NDJSON 输出（transcode.md §3）。App 走的就是这条路。
  bool json = false;

  /// ffmpeg 可执行文件路径；空 = 自动查找。
  std::string ffmpeg;

  /// 用过的预设，仅供 `job` 事件回显，不影响行为（预设已经展开进上面的字段了）。
  std::optional<Preset> preset;
};

/// parseArgs 之后该做什么。`--help` / `--version` 不是错误，但也不是任务。
enum class ParseAction { Run, Help, Version };

struct ParseResult {
  ParseAction action = ParseAction::Run;
  Options options;

  /// 非空表示参数错误，调用方应打印它并以退出码 2 结束（transcode.md §2.3）。
  /// 用字符串而不是错误码枚举：这些消息只给人看，每条都是一次性的。
  std::string error;

  bool ok() const { return error.empty(); }
};

/// 解析命令行。`argv[0]` 是程序名，会被跳过。
///
/// 不抛异常：参数错误是预期内的结果，走 [ParseResult::error]。
ParseResult parseArgs(int argc, const char* const* argv);

/// 同一套解析，但从一组已经拆好的参数来（不含程序名）。
/// 测试和 `transcode.start` 用这个入口。
ParseResult parseArgs(const std::vector<std::string>& args);

// —— 字符串 ↔ 枚举。两个方向都要：解析命令行要前者，NDJSON 回显要后者 ——

std::optional<Format> parseFormat(std::string_view s);
std::optional<Quality> parseQuality(std::string_view s);
std::optional<Structure> parseStructure(std::string_view s);
std::optional<Preset> parsePreset(std::string_view s);

const char* formatName(Format f);
const char* qualityName(Quality q);
const char* structureName(Structure s);
const char* presetName(Preset p);

/// 输出文件的扩展名，**带点**。AAC 封装成 `.m4a` 而不是 `.aac`——
/// 裸 ADTS 流很多播放器和设备认不出来（transcode.md §1）。
const char* extensionFor(Format f);

/// 这个格式是不是有损的。用来判断 transcode.md §1 的那条规则：
/// 有损源不默认转 FLAC。输入侧的格式也会走这个函数，所以它认的扩展名
/// 比 [Format] 多（ogg/opus/m4a/wma…）。
bool isLossyExtension(std::string_view extensionWithDot);

/// 默认并行度：CPU/2，至少 1。
int defaultJobs();

} // namespace yinxia::transcode
