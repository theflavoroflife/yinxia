// 用 ffprobe 探一下源文件（transcode.md §1 的那几条规则都依赖它）。
//
// 为什么不用已经在仓库里的 TagLib：TagLib 读的是标签，不读编解码细节——
// 它告诉不了我们"这条流是 attached_pic 还是真·视频"，也不区分
// `mp3float`/`mp3` 这种解码器名。而且 TagLib 是可选依赖
// （`-DYINXIA_WITH_TAGLIB=OFF` 的降级构建里根本没有），转码却是 PC 端的
// 核心功能，不该跟着它一起消失。
//
// 探测失败不是错误：[SourceInfo] 的每个字段都有"未知"状态，拿不到就让
// ffmpeg 自己决定，比我们猜一个值安全。
#pragma once

#include <optional>
#include <string>
#include <vector>

#include "encode.h"

namespace yinxia::transcode {

/// 从 ffmpeg 的路径推出同目录的 ffprobe。两者总是一起分发的。
/// 推不出来（文件不存在）返回空串。
std::string ffprobeFor(const std::string& ffmpegPath);

/// 解析 `ffprobe -print_format json -show_streams -show_format` 的输出。
///
/// 单独拆出来是为了能单测：真跑 ffprobe 需要机器上有 ffmpeg，而这段解析的
/// 边界（字段缺失、sample_rate 是字符串不是数字、封面流和真视频流的区别）
/// 恰恰是最容易写错的部分。
std::optional<SourceInfo> parseFfprobeJson(const std::string& json);

/// 跑一次 ffprobe。失败返回 `std::nullopt`——调用方应退回到全"未知"的
/// [SourceInfo]，而不是把这个文件判为失败。
std::optional<SourceInfo> probeFile(const std::string& ffprobePath, const std::string& file);

/// ffprobe 的参数表。公开只为了能在测试里钉住——`-v error` 丢了的话
/// stdout 里会混进 banner，JSON 就解析不了了。
std::vector<std::string> buildProbeArgs(const std::string& file);

} // namespace yinxia::transcode
