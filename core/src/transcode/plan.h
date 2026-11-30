// 从「用户给的那几个路径」到「每个文件该去哪儿、做什么」。
//
// transcode.md 里这一节的规则零散但都有脾气：目录递归、输出目录推导、
// 两种目录结构、重名加 ` (2)`、加密容器直接判死、已是目标格式就复制、
// 目标已存在默认跳过。把它们集中在这里，是为了让 job_runner 只剩下
// "按计划执行 + 报事件"，而这一层可以在临时目录里被完整验证。
//
// 刻意**不**在这里碰 ffmpeg：探测结果以参数形式传进来（[SourceInfo]），
// 单测就能构造出"96kHz 的有损源"这种现实中很难凑的组合。
#pragma once

#include <filesystem>
#include <optional>
#include <set>
#include <string>
#include <string_view>
#include <vector>

#include "encode.h"
#include "ndjson_writer.h"
#include "options.h"
#include "util/fs_name.h"

namespace yinxia::transcode {

/// 一个待处理的输入文件。
struct InputEntry {
  std::filesystem::path path;
  /// 相对输入根的路径，`/` 分隔。NDJSON 的 `file` 字段直接用它（§3：
  /// "一律使用相对输入根目录的路径，便于 UI 直接显示"）。
  std::string relative;
};

struct CollectResult {
  std::vector<InputEntry> entries;
  /// 非空表示有输入路径不存在/不可读。按 §2.3 该返回退出码 3。
  /// 注意这和"某个文件转换失败"不是一回事——那个是退出码 1。
  std::string error;
};

/// 递归展开用户给的输入路径。目录递归扫描，非音频文件忽略，顺序稳定
/// （按路径排序），这样中断重跑时进度条的推进方式是一致的。
CollectResult collectInputs(const std::vector<std::string>& inputs);

/// 这个扩展名是我们认的音频吗。目录递归时用来过滤。
bool isAudioExtension(std::string_view ext);

/// 加密容器（`.mflac` / `.mgg` / `.qmc*`）。§5 要求直接判 `drm_protected`
/// 并跳过，不尝试解析——交给 ffmpeg 只会得到一句没用的 "Invalid data"，
/// 而用户需要知道的是"这文件有 DRM"。
bool isDrmExtension(std::string_view ext);

/// 推导默认输出目录：`<输入目录同级>/<目录名>_<format>`（§2.1）。
/// 输入是文件时取它所在目录。多个输入时按第一个算。
std::filesystem::path defaultOutDir(const std::vector<std::string>& inputs, Format format);

enum class ItemAction {
  Encode, ///< 调 ffmpeg 重新编码
  Copy,   ///< 直接复制（§5「已是目标格式」/§1「有损源不包 FLAC」）
  Skip,   ///< 不处理，发 `skip` 事件
  Fail,   ///< 不处理，发 `error` 事件
};

struct ItemPlan {
  ItemAction action = ItemAction::Encode;
  std::filesystem::path output;
  /// 相对输出目录的路径，`done` 事件的 `out` 字段用。
  std::string outputRelative;
  /// Skip 时的理由：`target_exists` / `same_format` / `lossy_source` /
  /// `same_file`。和 error code 不是一套东西——跳过不影响退出码。
  std::string skipReason;
  ErrorCode errorCode = ErrorCode::Internal;
  std::string errorMessage;
};

/// 记住这一批里已经用掉的输出路径，用来实现 §5 的「冲突时自动加 ` (2)` 后缀」。
///
/// 只管**本次任务内部**的重名（flat 模式下 `A/01.flac` 和 `B/01.flac` 撞在
/// 一起）。磁盘上已经存在的文件不归它管，那是 skip/overwrite 策略的事。
/// 两者混在一起的话，`--overwrite` 重跑会把每个文件都写成 ` (2)`。
class NameRegistry {
 public:
  /// 登记一个输出路径；已被占用时返回加了 ` (2)` / ` (3)` … 的那个。
  std::filesystem::path take(const std::filesystem::path& desired);

  /// 登记这一批的输入文件。`-o` 指到源目录时，`a.flac → a.mp3` 可能正好
  /// 落在另一个输入 `a.mp3` 上——overwrite 策略下那就是把源文件覆盖掉了。
  /// planItem 用 [isInput] 把这种输出判成 skip/`same_file`。
  void reserveInput(const std::filesystem::path& input);
  bool isInput(const std::filesystem::path& path) const;

 private:
  std::set<std::string> used_;
  std::set<std::string> inputs_;
};

/// 决定一个文件的去向。[source] 是探测结果，`std::nullopt` 表示探测失败
/// ——那时按"保守地重新编码"处理，而不是跳过。
ItemPlan planItem(const Options& options, const std::filesystem::path& outDir,
                  const InputEntry& entry, const std::optional<SourceInfo>& source,
                  NameRegistry& names);

/// 把一段文本变成在三个平台上都能当文件名的样子。
/// 用于 `--structure artist-album` 下的目录名。
///
/// 实现搬去了 `util/fs_name.h`——下载器落盘（§6.5）要用同一套规则，而让
/// `download/` 去 include `transcode/plan.h` 显然不对。这里保留名字是因为
/// 它是 transcode 的词汇表的一部分，调用方不必关心它住在哪儿。
using util::sanitizeComponent;

/// Windows 下给超过 MAX_PATH 的绝对路径加 `\\?\` 前缀（§5）。
/// 其它平台原样返回。
std::string longPath(const std::filesystem::path& p);

} // namespace yinxia::transcode
