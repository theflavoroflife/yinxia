// ffmpeg 命令行拼装（docs/transcode.md §1、§5）。
//
// 这一层没有副作用，所以可以在没装 ffmpeg 的机器上全量验证。盯的是几条
// "错了会整批文件一起错、而且听不出来"的规则：降采样的触发条件、位深只对
// FLAC 生效、封面不存在时不能写 -map 0:v、以及"已是目标格式就复制"的边界。
#include <catch2/catch_test_macros.hpp>

#include <algorithm>
#include <string>
#include <vector>

#include "transcode/encode.h"

using namespace yinxia::transcode;

namespace {

Options optionsFor(std::vector<std::string> args) {
  auto r = parseArgs(args);
  REQUIRE(r.error.empty());
  return r.options;
}

bool has(const std::vector<std::string>& argv, const std::string& item) {
  return std::find(argv.begin(), argv.end(), item) != argv.end();
}

/// 找到 `flag` 紧跟着的那个值。没有这个 flag 就返回空串。
std::string valueOf(const std::vector<std::string>& argv, const std::string& flag) {
  auto it = std::find(argv.begin(), argv.end(), flag);
  if (it == argv.end() || it + 1 == argv.end()) return {};
  return *(it + 1);
}

SourceInfo flacSource(int sampleRate = 44100) {
  SourceInfo s;
  s.codec = "flac";
  s.sampleRate = sampleRate;
  s.bitsPerSample = 16;
  return s;
}

} // namespace

TEST_CASE("the input comes after -i and the output is last", "[transcode][encode]") {
  // ffmpeg 的参数是有位置语义的：-i 之前的是输入选项，之后的是输出选项，
  // 最后一个裸参数是输出文件。顺序错了它会把输出当成第二个输入。
  auto argv = buildEncodeArgs(optionsFor({"a.flac"}), flacSource(), "in.flac", "out.flac");
  REQUIRE(valueOf(argv, "-i") == "in.flac");
  CHECK(argv.back() == "out.flac");
}

TEST_CASE("ffmpeg is told not to touch stdin", "[transcode][encode]") {
  // 少了 -nostdin，批量跑时 ffmpeg 会读走调用方的 stdin，表现为"跑着跑着卡住"。
  auto argv = buildEncodeArgs(optionsFor({"a.flac"}), flacSource(), "in.flac", "out.flac");
  CHECK(has(argv, "-nostdin"));
  // -y：覆盖与否在 job_runner 里已经决定过了，到这里再弹交互式提问就是挂死。
  CHECK(has(argv, "-y"));
}

TEST_CASE("metadata is mapped explicitly", "[transcode][encode]") {
  // §5「元数据与封面原样保留」。
  auto argv = buildEncodeArgs(optionsFor({"a.flac"}), flacSource(), "in.flac", "out.flac");
  CHECK(valueOf(argv, "-map_metadata") == "0");
  CHECK(valueOf(argv, "-map") == "0:a:0");
}

TEST_CASE("the cover stream is only mapped when there is one", "[transcode][encode]") {
  // 写了 -map 0:v:0 而文件里没有视频流，ffmpeg 直接报错退出——整个文件失败，
  // 而原因只是"这张专辑没有内嵌封面"。
  auto bare = buildEncodeArgs(optionsFor({"a.flac"}), flacSource(), "in.flac", "out.flac");
  CHECK_FALSE(has(bare, "0:v:0"));

  auto src = flacSource();
  src.hasCover = true;
  auto withCover = buildEncodeArgs(optionsFor({"a.flac"}), src, "in.flac", "out.flac");
  CHECK(has(withCover, "0:v:0"));
  CHECK(valueOf(withCover, "-c:v") == "copy");
  // 没有 attached_pic，封面会被当成一条真正的视频流，播放器会把它当 MV。
  CHECK(valueOf(withCover, "-disposition:v") == "attached_pic");
}

TEST_CASE("flac keeps the original sample rate", "[transcode][encode]") {
  // §1：FLAC 保留原采样率，哪怕是 96k。
  auto argv = buildEncodeArgs(optionsFor({"a.flac"}), flacSource(96000), "in.flac", "out.flac");
  CHECK(valueOf(argv, "-ar").empty());
}

TEST_CASE("lossy output above 48k is downsampled", "[transcode][encode]") {
  // §1：「采样率高于 48 kHz 且输出为 MP3/AAC 时，自动降到 48 kHz」。
  auto o = optionsFor({"-f", "mp3", "a.flac"});
  CHECK(resolveSampleRate(o, flacSource(96000)) == 48000);
  CHECK(resolveSampleRate(o, flacSource(88200)) == 48000);
  // 边界：48k 本身不动。
  CHECK_FALSE(resolveSampleRate(o, flacSource(48000)).has_value());
  CHECK_FALSE(resolveSampleRate(o, flacSource(44100)).has_value());
  // 探测失败（0）时不猜，交给 ffmpeg 保持原值。
  CHECK_FALSE(resolveSampleRate(o, flacSource(0)).has_value());
}

TEST_CASE("an explicit sample rate wins over the downsample rule", "[transcode][encode]") {
  auto o = optionsFor({"-f", "mp3", "--sample-rate", "96000", "a.flac"});
  CHECK(resolveSampleRate(o, flacSource(96000)) == 96000);
  auto argv = buildEncodeArgs(o, flacSource(96000), "in.flac", "out.mp3");
  CHECK(valueOf(argv, "-ar") == "96000");
}

TEST_CASE("bit depth only applies to flac", "[transcode][encode]") {
  // 有损编码器内部是浮点，给它 -sample_fmt s16 只会换来"不支持的采样格式"。
  auto lossy = optionsFor({"-f", "mp3", "--bit-depth", "16", "a.flac"});
  CHECK_FALSE(resolveBitDepth(lossy, flacSource()).has_value());
  auto argv = buildEncodeArgs(lossy, flacSource(), "in.flac", "out.mp3");
  CHECK(valueOf(argv, "-sample_fmt").empty());
}

TEST_CASE("24 bit flac carries its real depth", "[transcode][encode]") {
  // ffmpeg 的 flac 编码器只收 s16/s32，24bit 要用 s32 承载再声明有效位数；
  // 只写 s32 出来的是 32bit FLAC，Walkman 这类设备不认。
  auto argv = buildEncodeArgs(optionsFor({"--bit-depth", "24", "a.flac"}), flacSource(), "in.flac",
                              "out.flac");
  CHECK(valueOf(argv, "-sample_fmt") == "s32");
  CHECK(valueOf(argv, "-bits_per_raw_sample") == "24");

  auto sixteen = buildEncodeArgs(optionsFor({"--bit-depth", "16", "a.flac"}), flacSource(),
                                 "in.flac", "out.flac");
  CHECK(valueOf(sixteen, "-sample_fmt") == "s16");
  CHECK_FALSE(has(sixteen, "-bits_per_raw_sample"));
}

TEST_CASE("the walkman preset produces 16 bit flac", "[transcode][encode]") {
  // §2.2 的验收目标就是这一条命令的结果能在 NW-WM1 上播。
  auto argv = buildEncodeArgs(optionsFor({"--preset", "walkman", "a.flac"}), flacSource(),
                              "in.flac", "out.flac");
  CHECK(valueOf(argv, "-c:a") == "flac");
  CHECK(valueOf(argv, "-sample_fmt") == "s16");
  CHECK(valueOf(argv, "-compression_level") == "8");
}

TEST_CASE("the walkman preset turns non-jpeg covers into jpeg", "[transcode][encode]") {
  // Walkman 只显示 JPEG 封面：PNG 原样复制过去，设备上就是一块灰。
  auto walkman = optionsFor({"--preset", "walkman", "a.flac"});
  auto png = flacSource();
  png.hasCover = true;
  png.coverCodec = "png";
  CHECK(valueOf(buildEncodeArgs(walkman, png, "in.flac", "out.flac"), "-c:v") == "mjpeg");

  auto jpeg = png;
  jpeg.coverCodec = "mjpeg";
  CHECK(valueOf(buildEncodeArgs(walkman, jpeg, "in.flac", "out.flac"), "-c:v") == "copy");

  // 没用 walkman 预设：什么封面都原样复制。
  CHECK(valueOf(buildEncodeArgs(optionsFor({"a.flac"}), png, "in.flac", "out.flac"), "-c:v") ==
        "copy");
}

TEST_CASE("mp3 uses lame and writes id3v2.3", "[transcode][encode]") {
  auto argv = buildEncodeArgs(optionsFor({"-f", "mp3", "a.flac"}), flacSource(), "in.flac",
                              "out.mp3");
  CHECK(valueOf(argv, "-c:a") == "libmp3lame");
  CHECK(valueOf(argv, "-b:a") == "320k");
  // ffmpeg 默认写 v2.4，车机和 Walkman 都只认 v2.3——两边都要，就不做成选项。
  CHECK(valueOf(argv, "-id3v2_version") == "3");
}

TEST_CASE("vbr0 becomes a quality switch not a bitrate", "[transcode][encode]") {
  // -q:a 和 -b:a 是两套互斥的开关，同时写 ffmpeg 会按后者来，VBR 就失效了。
  auto argv = buildEncodeArgs(optionsFor({"-f", "mp3", "-q", "vbr0", "a.flac"}), flacSource(),
                              "in.flac", "out.mp3");
  CHECK(valueOf(argv, "-q:a") == "0");
  CHECK_FALSE(has(argv, "-b:a"));
}

TEST_CASE("aac is muxed as faststart mp4", "[transcode][encode]") {
  auto argv = buildEncodeArgs(optionsFor({"-f", "aac", "a.flac"}), flacSource(), "in.flac",
                              "out.m4a");
  CHECK(valueOf(argv, "-c:a") == "aac");
  CHECK(valueOf(argv, "-b:a") == "256k");
  CHECK(valueOf(argv, "-f") == "mp4");
  // 没有 faststart，中途被打断的文件连头都读不出来。
  CHECK(valueOf(argv, "-movflags") == "+faststart");
}

TEST_CASE("same format with default options can be copied", "[transcode][encode]") {
  // §5「已是目标格式且参数一致时直接复制，不重编码」。
  CHECK(canCopyInsteadOfEncode(optionsFor({"a.flac"}), flacSource()));
}

TEST_CASE("anything that could change the audio disables the copy", "[transcode][encode]") {
  CHECK_FALSE(canCopyInsteadOfEncode(optionsFor({"--sample-rate", "44100", "a.flac"}), flacSource()));
  CHECK_FALSE(canCopyInsteadOfEncode(optionsFor({"--bit-depth", "16", "a.flac"}), flacSource()));
  CHECK_FALSE(canCopyInsteadOfEncode(optionsFor({"--flac-level", "5", "a.flac"}), flacSource()));
  // walkman 会把位深钉到 16，所以也不能复制。
  CHECK_FALSE(canCopyInsteadOfEncode(optionsFor({"--preset", "walkman", "a.flac"}), flacSource()));
}

TEST_CASE("a lossy source is never copied even into the same codec", "[transcode][encode]") {
  // 源是 128k 的 mp3、目标是 320k，复制一下就宣布"完成"是在骗人；
  // 而源码率我们未必探测得到，所以这里一刀切。
  SourceInfo mp3;
  mp3.codec = "mp3";
  mp3.sampleRate = 44100;
  mp3.lossy = true;
  CHECK_FALSE(canCopyInsteadOfEncode(optionsFor({"-f", "mp3", "a.mp3"}), mp3));
}

TEST_CASE("codec names map to the output formats", "[transcode][encode]") {
  CHECK(codecMatchesFormat("flac", Format::Flac));
  CHECK(codecMatchesFormat("FLAC", Format::Flac)); // ffprobe 的大小写不保证
  CHECK(codecMatchesFormat("mp3float", Format::Mp3)); // ffmpeg 的解码器名
  CHECK(codecMatchesFormat("aac", Format::Aac));
  CHECK_FALSE(codecMatchesFormat("alac", Format::Flac)); // 同样无损，不是一回事
  CHECK_FALSE(codecMatchesFormat("", Format::Flac));
}

TEST_CASE("the displayed command quotes paths with spaces", "[transcode][encode]") {
  // 只给人看的——dry-run 的输出里如果路径不带引号，用户会以为自己能粘回去跑。
  auto line = formatCommand({"ffmpeg", "-i", "D:/My Music/a.flac", "out.flac"});
  CHECK(line == "ffmpeg -i \"D:/My Music/a.flac\" out.flac");
}

TEST_CASE("an explicit ffmpeg path is never silently replaced", "[transcode][encode]") {
  // 用户指定了哪个 ffmpeg 却被换成 PATH 里另一个版本，比"找不到"难查得多。
  CHECK(findFfmpeg("Z:/definitely/not/here/ffmpeg.exe").empty());
}
