// design.md §14.8 util/fs_name。
//
// 这个函数的产物是**真的要拿去 open() 的路径**（§6.5 的下载落盘、§6.6 的转码
// 输出），所以测的不是"看着像个文件名"，而是三条会在真机上炸的边界：Windows
// 的保留字符与保留名、文件系统的单段字节上限、以及截断不能截在半个汉字中间。
#include <catch2/catch_test_macros.hpp>

#include <filesystem>
#include <fstream>
#include <string>

#include "ffi_test_util.h"
#include "util/fs_name.h"

namespace fs = std::filesystem;
using yinxia::util::kMaxComponentBytes;
using yinxia::util::sanitizeComponent;
using yinxia::util::uniquePath;
using yxtest::TempDir;

namespace {

void touch(const fs::path& p) {
  fs::create_directories(p.parent_path());
  std::ofstream(p, std::ios::binary) << "x";
}

/// 粗略的 UTF-8 合法性检查：只关心"续字节的数量和首字节声明的一致"，
/// 这正是截断截错位置时唯一会坏掉的性质。
bool isValidUtf8(const std::string& s) {
  size_t i = 0;
  while (i < s.size()) {
    const auto c = static_cast<unsigned char>(s[i]);
    size_t extra = 0;
    if (c < 0x80) extra = 0;
    else if ((c & 0xE0) == 0xC0) extra = 1;
    else if ((c & 0xF0) == 0xE0) extra = 2;
    else if ((c & 0xF8) == 0xF0) extra = 3;
    else return false; // 以续字节或非法首字节开头
    if (i + extra >= s.size()) return false;
    for (size_t k = 1; k <= extra; ++k) {
      if ((static_cast<unsigned char>(s[i + k]) & 0xC0) != 0x80) return false;
    }
    i += extra + 1;
  }
  return true;
}

const std::string kHan = "\xe4\xb8\x80"; // 「一」，UTF-8 三字节

} // namespace

TEST_CASE("sanitizeComponent replaces what Windows forbids", "[util][fsname]") {
  // `AC/DC` 不处理会凭空多出一层目录；冒号在 Windows 上是盘符分隔符。
  CHECK(sanitizeComponent("AC/DC") == "AC_DC");
  CHECK(sanitizeComponent("a:b*c?") == "a_b_c_");
  CHECK(sanitizeComponent("back\\slash") == "back_slash");
  CHECK(sanitizeComponent("pipe|and<angle>") == "pipe_and_angle_");
  CHECK(sanitizeComponent("quo\"te") == "quo_te");
  // 控制字符在哪个系统上都不该进文件名。
  CHECK(sanitizeComponent(std::string("tab\there")) == "tab_here");
  CHECK(sanitizeComponent(std::string("nul\0byte", 8)) == "nul_byte");
}

TEST_CASE("sanitizeComponent trims the edges Windows cannot keep", "[util][fsname]") {
  // 结尾的点和空格能创建出来，但之后打不开也删不掉。
  CHECK(sanitizeComponent("trailing.") == "trailing");
  CHECK(sanitizeComponent("trailing...") == "trailing");
  CHECK(sanitizeComponent("trailing ") == "trailing");
  CHECK(sanitizeComponent("  spaced  ") == "spaced");
  // 中间和开头的点是合法的，别顺手删掉。
  CHECK(sanitizeComponent("Mr. Big") == "Mr. Big");
  CHECK(sanitizeComponent(".hidden") == ".hidden");
}

TEST_CASE("sanitizeComponent never returns an empty component", "[util][fsname]") {
  // 空串当成路径段会让 `dir / ""` 变成 `dir/`，后面接上扩展名就成了 `.mp3`
  // ——一个隐藏文件。
  CHECK(sanitizeComponent("") == "_");
  CHECK(sanitizeComponent("...") == "_");
  CHECK(sanitizeComponent("   ") == "_");
}

TEST_CASE("sanitizeComponent leaves a well formed name alone", "[util][fsname]") {
  CHECK(sanitizeComponent("\xe6\x9e\x97\xe6\xb5\xb7") ==
        "\xe6\x9e\x97\xe6\xb5\xb7");                            // 林海
  CHECK(sanitizeComponent("01 - Intro (Live)") == "01 - Intro (Live)");
}

TEST_CASE("sanitizeComponent caps a component at the byte limit", "[util][fsname]") {
  // ext4 的单段上限是 255 字节。超了的后果不是名字难看，是 `open` 直接
  // ENAMETOOLONG——整首歌落不了盘。
  const auto out = sanitizeComponent(std::string(1000, 'a'));
  CHECK(out.size() == kMaxComponentBytes);
  CHECK(out == std::string(kMaxComponentBytes, 'a'));
  // 没超的一个字节都不许动。
  CHECK(sanitizeComponent(std::string(kMaxComponentBytes, 'a')).size() == kMaxComponentBytes);
}

TEST_CASE("a truncated component is still valid UTF-8", "[util][fsname]") {
  // 一个汉字三字节，200 不是 3 的倍数，一刀切必然切在字符中间。坏掉的 UTF-8
  // 会一路传染到 `tracks.path`、再到 §4.1 的 JSON 序列化。
  std::string long_;
  for (int i = 0; i < 200; ++i) long_ += kHan;
  const auto out = sanitizeComponent(long_);

  CHECK(out.size() <= kMaxComponentBytes);
  CHECK(out.size() % kHan.size() == 0);
  CHECK(isValidUtf8(out));
  // 能放下 66 个完整汉字（66 × 3 = 198），第 67 个放不下。
  CHECK(out.size() == 198);
}

TEST_CASE("truncation does not expose a new trailing dot", "[util][fsname]") {
  // 砍到一半正好露出一个点的话，前面那条"结尾不能是点"的规则就白做了。
  const std::string text = std::string(kMaxComponentBytes - 1, 'a') + "." + std::string(50, 'b');
  const auto out = sanitizeComponent(text);
  CHECK(out == std::string(kMaxComponentBytes - 1, 'a'));
}

TEST_CASE("DOS device names are defused", "[util][fsname]") {
  // 一首叫《Con》的歌在 Windows 上压根建不出文件，`fopen` 会打开控制台。
  CHECK(sanitizeComponent("CON") == "CON_");
  CHECK(sanitizeComponent("con") == "con_");
  CHECK(sanitizeComponent("NUL") == "NUL_");
  CHECK(sanitizeComponent("aux") == "aux_");
  CHECK(sanitizeComponent("PRN") == "PRN_");
  CHECK(sanitizeComponent("COM1") == "COM1_");
  CHECK(sanitizeComponent("lpt9") == "lpt9_");
  CHECK(sanitizeComponent("COM0") == "COM0_");
  // 带扩展名一样是设备；`_` 插在设备名那一截后面，扩展名保持原样。
  CHECK(sanitizeComponent("Con.Man") == "Con_.Man");
  // 尾随空格不解围（这里的空格先被边缘修剪吃掉了，结果仍是设备名）。
  CHECK(sanitizeComponent("CON ") == "CON_");
}

TEST_CASE("names that merely look like a device are left alone", "[util][fsname]") {
  CHECK(sanitizeComponent("CONCERT") == "CONCERT");
  CHECK(sanitizeComponent("Control") == "Control");
  CHECK(sanitizeComponent("COM") == "COM");     // 没有数字
  CHECK(sanitizeComponent("COM10") == "COM10"); // 只有一位数字才是设备
  CHECK(sanitizeComponent("NULL") == "NULL");
  // 开头的空格不会被 Windows 忽略，所以这不是设备名——但边缘修剪会把它去掉，
  // 于是最终还是得挡下来。
  CHECK(sanitizeComponent(" CON") == "CON_");
}

TEST_CASE("uniquePath leaves a free name untouched", "[util][fsname]") {
  TempDir dir;
  const auto p = dir.path / "song.mp3";
  CHECK(uniquePath(p) == p);
}

TEST_CASE("uniquePath counts up past what already exists", "[util][fsname]") {
  TempDir dir;
  touch(dir.path / "song.mp3");
  CHECK(uniquePath(dir.path / "song.mp3") == dir.path / "song (2).mp3");

  touch(dir.path / "song (2).mp3");
  touch(dir.path / "song (3).mp3");
  CHECK(uniquePath(dir.path / "song.mp3") == dir.path / "song (4).mp3");
}

TEST_CASE("uniquePath puts the number before the extension", "[util][fsname]") {
  // 加在最后会变成 `song.mp3 (2)`——文件管理器和播放器都认不出格式了。
  TempDir dir;
  touch(dir.path / "a.b.flac");
  CHECK(uniquePath(dir.path / "a.b.flac").extension() == ".flac");
  CHECK(uniquePath(dir.path / "a.b.flac") == dir.path / "a.b (2).flac");

  // 没有扩展名的照样能数下去。
  touch(dir.path / "noext");
  CHECK(uniquePath(dir.path / "noext") == dir.path / "noext (2)");
}
