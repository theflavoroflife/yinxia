// ffprobe 输出的解析（core/src/transcode/probe.h）。
//
// 用例里的 JSON 片段都是真实 ffprobe 输出删剪过的——尤其是 `sample_rate`
// 是字符串这一点，看着像笔误，但 ffprobe 确实是那么输出的，按数字去读会
// 静默拿到 0，然后"高于 48k 自动降采样"那条规则就永远不触发。
#include <catch2/catch_test_macros.hpp>

#include <algorithm>
#include <string>

#include "transcode/probe.h"

using namespace yinxia::transcode;

namespace {

/// 一份最小但形状真实的 ffprobe 输出。
std::string flacJson(const char* extraStream = "") {
  return std::string(R"({
    "streams": [
      {
        "index": 0,
        "codec_name": "flac",
        "codec_type": "audio",
        "sample_rate": "96000",
        "channels": 2,
        "bits_per_raw_sample": "24"
      })") +
         extraStream + R"(
    ],
    "format": {"format_name": "flac", "duration": "251.000000"}
  })";
}

} // namespace

TEST_CASE("a plain audio stream is read", "[transcode][probe]") {
  auto info = parseFfprobeJson(flacJson());
  REQUIRE(info.has_value());
  CHECK(info->codec == "flac");
  // sample_rate 在 ffprobe 里是字符串。按数字读会拿到 0，然后降采样规则失效。
  CHECK(info->sampleRate == 96000);
  CHECK(info->bitsPerSample == 24);
  CHECK_FALSE(info->lossy);
  CHECK_FALSE(info->hasCover);
}

TEST_CASE("an attached picture counts as a cover", "[transcode][probe]") {
  auto info = parseFfprobeJson(flacJson(R"(,
      {
        "index": 1,
        "codec_name": "mjpeg",
        "codec_type": "video",
        "disposition": {"attached_pic": 1}
      })"));
  REQUIRE(info.has_value());
  CHECK(info->hasCover);
  CHECK(info->coverCodec == "mjpeg");
}

TEST_CASE("a real video stream is not a cover", "[transcode][probe]") {
  // 把真视频流当封面 `-c:v copy` 进去，产出的是播放器读不懂的东西。
  auto info = parseFfprobeJson(flacJson(R"(,
      {
        "index": 1,
        "codec_name": "h264",
        "codec_type": "video",
        "disposition": {"attached_pic": 0}
      })"));
  REQUIRE(info.has_value());
  CHECK_FALSE(info->hasCover);
}

TEST_CASE("a missing disposition is not a cover", "[transcode][probe]") {
  auto info = parseFfprobeJson(flacJson(R"(,
      {"index": 1, "codec_name": "mjpeg", "codec_type": "video"})"));
  REQUIRE(info.has_value());
  CHECK_FALSE(info->hasCover);
}

TEST_CASE("lossy codecs are recognised", "[transcode][probe]") {
  auto mp3 = parseFfprobeJson(R"({"streams":[
    {"codec_name":"mp3","codec_type":"audio","sample_rate":"44100"}]})");
  REQUIRE(mp3.has_value());
  CHECK(mp3->lossy);

  auto aac = parseFfprobeJson(R"({"streams":[
    {"codec_name":"aac","codec_type":"audio","sample_rate":"44100"}]})");
  REQUIRE(aac.has_value());
  CHECK(aac->lossy);
}

TEST_CASE("lossless codecs are not flagged as lossy", "[transcode][probe]") {
  // pcm_* 有一大堆变体，按前缀认。alac 是 flac 之外另一个常见无损。
  for (const char* codec : {"flac", "alac", "wavpack", "pcm_s16le", "pcm_s24be", "ape", "tta"}) {
    auto info = parseFfprobeJson(std::string(R"({"streams":[{"codec_name":")") + codec +
                                 R"(","codec_type":"audio","sample_rate":"44100"}]})");
    INFO("codec = " << codec);
    REQUIRE(info.has_value());
    CHECK_FALSE(info->lossy);
  }
}

TEST_CASE("bits_per_sample is the fallback", "[transcode][probe]") {
  // 24bit FLAC 装在 s32 里时 bits_per_raw_sample 才是真实位深；
  // 但 WAV 这类容器只给 bits_per_sample。
  auto info = parseFfprobeJson(R"({"streams":[
    {"codec_name":"pcm_s16le","codec_type":"audio","sample_rate":"44100","bits_per_sample":16}]})");
  REQUIRE(info.has_value());
  CHECK(info->bitsPerSample == 16);
}

TEST_CASE("a file without an audio stream is not probeable", "[transcode][probe]") {
  // 封面图片、歌词文件被误当成输入时走到这儿。
  CHECK_FALSE(parseFfprobeJson(R"({"streams":[
    {"codec_name":"mjpeg","codec_type":"video"}]})")
                  .has_value());
}

TEST_CASE("garbage output does not throw", "[transcode][probe]") {
  // ffprobe 偶尔会在非零退出时吐半截输出。探测失败只该让这个文件退回
  // "全未知"，不该把异常抛穿整个批处理。
  CHECK_FALSE(parseFfprobeJson("").has_value());
  CHECK_FALSE(parseFfprobeJson("not json at all").has_value());
  CHECK_FALSE(parseFfprobeJson(R"({"streams": "oops"})").has_value());
  CHECK_FALSE(parseFfprobeJson(R"({"streams":[{)").has_value());
}

TEST_CASE("the probe command keeps stdout clean", "[transcode][probe]") {
  auto args = buildProbeArgs("D:/My Music/a.flac");
  // -v error 丢了的话 banner 会混进 stdout，JSON 直接解析不了。
  auto v = std::find(args.begin(), args.end(), "-v");
  REQUIRE(v != args.end());
  CHECK(*(v + 1) == "error");
  CHECK(std::find(args.begin(), args.end(), "json") != args.end());
  CHECK(args.back() == "D:/My Music/a.flac");
}

TEST_CASE("ffprobe is looked for next to ffmpeg", "[transcode][probe]") {
  // 路径不存在时返回空串而不是一个猜出来的路径：调用方据此退回"不探测"，
  // 而不是去执行一个不存在的程序再等它失败。
  CHECK(ffprobeFor("").empty());
  CHECK(ffprobeFor("Z:/nope/ffmpeg.exe").empty());
  CHECK(ffprobeFor("Z:/nope/something-else.exe").empty());
}
