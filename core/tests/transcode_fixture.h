#pragma once
// 转码用例共用的"假音频文件"约定。
//
// 构建树里的假 ffprobe（fake/fake_ffmpeg.cpp）直接把输入文件的内容当成探测
// 结果打出来，所以一个"音频文件"的内容就是一段 ffprobe JSON。这让用例可以
// 凭空造出"96kHz 的有损源"这种现实中很难凑齐的组合，代价是这份约定必须有
// 一个明确的出处——否则两个 test_*.cpp 各写一份，哪天改了字段名就只有一边
// 跟着改。
#include <filesystem>
#include <fstream>
#include <string>

namespace yxtest {

/// 一份能让假 ffprobe 满意的探测结果。
inline std::string probeJson(const char* codec = "flac", int sampleRate = 44100,
                             const char* artist = "", const char* album = "") {
  std::string tags;
  if (*artist || *album) {
    tags = std::string(R"(, "tags": {"ARTIST": ")") + artist + R"(", "ALBUM": ")" + album + R"("})";
  }
  return std::string(R"({"streams":[{"codec_name":")") + codec +
         R"(","codec_type":"audio","sample_rate":")" + std::to_string(sampleRate) +
         R"("}], "format": {"format_name":"x")" + tags + "}}";
}

inline void writeAudio(const std::filesystem::path& p, const std::string& json) {
  std::filesystem::create_directories(p.parent_path());
  std::ofstream(p, std::ios::binary) << json;
}

} // namespace yxtest
